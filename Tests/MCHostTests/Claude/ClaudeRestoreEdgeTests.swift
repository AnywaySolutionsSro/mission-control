import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C5: what a restore does with a journal that is incomplete, hostile or late, and that it
/// can be repeated without a second effect.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeRestoreEdgeTests {
    private typealias H = SessionHarness
    private typealias R = RestoreHarness
    private let incomplete = "history-incomplete"

    private func replay(_ more: [(JournalRecord.Direction, String)], exit: AgentExit? = nil) -> TransportReplay {
        TransportReplay(records: R.journal(more), gaps: [], exit: exit)
    }

    // MARK: Incomplete history

    @Test func aDroppedLineIsShownAsIncompleteHistory() async throws {
        // Record 12, the complete reply, was too long to keep.
        let whole = R.replay("claude/journal-idle")
        let kept = whole.records.filter { $0.seq != 12 }
        let replay = TransportReplay(records: kept, gaps: [], drops: [JournalDrop(seq: 12, bytes: 9_000_000)], exit: nil)
        let events = try await R.events(replay: replay)
        // In its place, between the pieces before it and the turn's end after it.
        let place = try #require(events.firstIndex(of: .notice(.oversizedLine(9_000_000))))
        let lastPiece = try #require(events.lastIndex { if case .textDelta = $0 { true } else { false } })
        let end = try #require(events.firstIndex { H.isTurnEnd($0) })
        #expect(lastPiece < place && place < end)
        #expect(H.warnings(events) == [incomplete])
        // A length that makes no sense is shown as 0, as for a live line.
        let odd = TransportReplay(records: R.journal(), gaps: [], drops: [JournalDrop(seq: 3, bytes: -5)], exit: nil)
        #expect(try await R.events(replay: odd).contains(.notice(.oversizedLine(0))))
    }

    @Test func linesLostAtTheEndAreShownAsIncompleteHistory() async throws {
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "", lost: 3)
        let whole = R.replay("claude/journal-mid-turn")
        let (session, _) = R.make(replay: TransportReplay(records: whole.records, gaps: [], exit: exit))
        try await session.start()
        let events = await H.allEvents(session)
        // The warning comes before the end, and the exit still says how many.
        #expect(events.suffix(3) == [
            .notice(.warning(incomplete)), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit),
        ])
        #expect(H.warnings(events) == [incomplete])
    }

    @Test func aCompleteJournalRaisesNoWarning() async throws {
        for fixture in R.fixtures {
            #expect(H.warnings(try await R.events(replay: fixture)).isEmpty, "\(fixture)")
        }
    }

    @Test func aLiveSessionSaysTheSameAsARestoredOne() async throws {
        // A drop and an exit that lost lines, met live and met in a journal.
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "", lost: 2)
        let records = R.journal([(.hostToAgent, R.userLine()), (.agentToHost, R.initLine())])
        let drops = [JournalDrop(seq: 5, bytes: 9), JournalDrop(seq: 6, bytes: 8)]
        let restored = try await R.events(replay: TransportReplay(records: records, gaps: [], drops: drops, exit: exit))
        let transport = HandTransport()
        let session = try await H.started(transport)
        _ = try await session.send(H.input("go", id: R.message))
        transport.send(R.initLine())
        transport.output.yield(.oversizedLine(bytes: 9))
        transport.output.yield(.oversizedLine(bytes: 8))
        transport.output.yield(.exited(exit))
        transport.output.finish()
        let live = await H.allEvents(session)
        #expect(live == restored)
        // Once, at the first line that is gone, although more follow and the exit lost two.
        #expect(live.suffix(5) == [
            .notice(.oversizedLine(9)), .notice(.warning(incomplete)), .notice(.oversizedLine(8)),
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit),
        ])
    }

    // MARK: Cancelled messages

    @Test func aMessageCancelledBeforeTheRestartIsDroppedOnce() async throws {
        let events = try await R.events(replay: "claude/journal-cancelled-message")
        let states = events.compactMap { event -> InputState? in if case .inputState(R.second, let state) = event { state } else { nil } }
        #expect(states == [.queued, .dropped])
        // It was given back, so the turn ending says nothing more about it, and it is not shown.
        #expect(!events.contains { if case .item(let item) = $0 { item.kind == .userMessage(text: "And then say bye") } else { false } })
    }

    @Test func aCancelAnsweredAfterTheRestartStillDropsTheMessage() async throws {
        // The first host asked and was gone before the CLI answered.
        let asked = replay([
            (.hostToAgent, R.userLine()), (.agentToHost, R.initLine()), (.hostToAgent, R.userLine("more", id: R.second)),
            (.agentToHost, R.lifecycle("queued", id: R.second)), (.hostToAgent, R.cancel("octopod_2", id: R.second)),
        ])
        let (session, transport) = R.make(replay: asked)
        try await session.start()
        transport.send(R.answer("octopod_2", #"{"cancelled":true}"#))
        transport.send(R.answer("octopod_2", #"{"cancelled":true}"#))
        transport.send(R.result)
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.count { $0 == .inputState(clientId: R.second, .dropped) } == 1)
        _ = await session.stop()
    }

    @Test func aCancelThatWasRefusedOrNamesAnotherMessageDropsNothing() async throws {
        let stranger = UUID(uuidString: "00000000-0000-4000-8000-0000000000a9")!
        let records = replay([
            (.hostToAgent, R.userLine()), (.agentToHost, R.initLine()),
            (.hostToAgent, R.cancel("octopod_2")), (.agentToHost, R.answer("octopod_2", #"{"cancelled":false}"#)),
            (.hostToAgent, R.cancel("octopod_3", id: stranger)), (.agentToHost, R.answer("octopod_3", #"{"cancelled":true}"#)),
            (.hostToAgent, #"{"request":{"subtype":"cancel_async_message"},"request_id":"octopod_4","type":"control_request"}"#),
            (.agentToHost, R.answer("octopod_4", #"{"cancelled":true}"#)),
        ])
        let events = try await R.events(replay: records)
        #expect(!events.contains { if case .inputState(_, .dropped) = $0 { true } else { false } })
    }

    @Test func anAnswerLostInAGapIsNotWaitedFor() async throws {
        // The answer to the cancel may be among the missing lines: a later answer under
        // that id is not taken for it.
        let records = R.journal([
            (.hostToAgent, R.userLine()), (.agentToHost, R.initLine()), (.hostToAgent, R.cancel("octopod_2")),
        ]) + [R.record(9, .agentToHost, R.answer("octopod_2", #"{"cancelled":true}"#))]
        let events = try await R.events(replay: TransportReplay(records: records, gaps: [6...8], exit: nil))
        #expect(!events.contains(.inputState(clientId: R.message, .dropped)))
    }

    @Test func onlySoManyCancelsAreRemembered() async throws {
        let cancels = (0..<(ControlCorrelator.maxPending + 1)).map { (JournalRecord.Direction.hostToAgent, R.cancel("octopod_\($0 + 2)")) }
        let last = "octopod_\(ControlCorrelator.maxPending + 2)"
        let records = replay([(.hostToAgent, R.userLine()), (.agentToHost, R.initLine())] + cancels + [
            (.agentToHost, R.answer(last, #"{"cancelled":true}"#)), (.agentToHost, R.answer("octopod_2", #"{"cancelled":true}"#)),
        ])
        let events = try await R.events(replay: records)
        // The one past the bound was not kept; the first one was.
        #expect(events.count { $0 == .inputState(clientId: R.message, .dropped) } == 1)
    }

    // MARK: When the journal may be cut

    @Test func aSessionAtRestMayBeCut() async throws {
        let (idle, _) = R.make(replay: "claude/journal-idle")
        try await idle.start()
        #expect(await idle.mayCheckpoint)
        _ = await idle.stop()
        // Stopped, or never started: no.
        #expect(!(await idle.mayCheckpoint))
        #expect(!(await R.make(replay: nil).0.mayCheckpoint))
    }

    @Test func aSessionThatARestoreWouldGetWrongMayNotBeCut() async throws {
        let turn: [(JournalRecord.Direction, String)] = [(.hostToAgent, R.userLine()), (.agentToHost, R.initLine())]
        let cases: [(String, [(JournalRecord.Direction, String)])] = [
            ("a turn runs", turn),
            ("a request is open", turn + [(.agentToHost, R.request("f1")), (.agentToHost, R.result)]),
            // The turn ended with a second message still in the CLI's queue: cut here, a
            // restore would not know that message's id and would not show it.
            ("a message is queued", turn + [
                (.hostToAgent, R.userLine("more", id: R.second)), (.agentToHost, R.lifecycle("queued", id: R.second)), (.agentToHost, R.result),
            ]),
            ("a message was written and its turn has not begun", [(.hostToAgent, R.userLine())]),
        ]
        for (what, records) in cases {
            let (session, _) = R.make(replay: replay(records))
            try await session.start()
            #expect(!(await session.mayCheckpoint), "\(what)")
            // The event alone would have allowed it.
            #expect(ClaudeLaunch.isCheckpoint(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)), openApprovals: 0))
            _ = await session.stop()
        }
        // Once the queued message has started and its turn ended, the session is at rest.
        let (session, transport) = R.make(replay: replay(cases[2].1))
        try await session.start()
        transport.send(R.lifecycle("started", id: R.second))
        transport.send(R.initLine())
        transport.send(R.result)
        _ = await H.events(session, until: H.isTurnEnd)
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(await session.mayCheckpoint)
        _ = await session.stop()
    }

    @Test func aRefusalThatIsStillBeingWrittenHoldsTheCut() async throws {
        let (session, transport) = R.make(replay: replay([]))
        try await session.start()
        #expect(await session.mayCheckpoint)
        transport.live.block()
        transport.send(R.request("x1", subtype: "hook_callback", more: ""))
        await H.eventually("the refusal is being written") { transport.live.stuckWrites == 1 }
        #expect(!(await session.mayCheckpoint))
        _ = await session.stop()
    }

    // MARK: Repeating

    @Test func restoringTheSameJournalAgainGivesTheSameSessionAndWritesNothing() async throws {
        // An app that restarts three times restores three times.
        let first = try await R.events(replay: "claude/journal-open-approval")
        for _ in 0..<2 {
            let (session, transport) = R.make(replay: "claude/journal-open-approval")
            try await session.start()
            #expect(transport.written.isEmpty)
            _ = await session.stop()
            #expect(await H.allEvents(session) == first)
        }
    }

    @Test func aSecondRestoreOfOneSessionIsRefusedAndAddsNothing() async throws {
        let replay = R.replay("claude/journal-open-approval")
        let (session, _) = R.make(replay: nil)
        try await session.restore(from: replay)
        await #expect(throws: AgentFailure.refused("already started")) { try await session.restore(from: replay) }
        await #expect(throws: AgentFailure.refused("already started")) { try await session.start() }
        #expect(H.approvals(await H.allEvents(session)).count == 1)
        // A session that was started is not restored over either.
        let (started, _) = R.make(replay: replay)
        try await started.start()
        await #expect(throws: AgentFailure.refused("already started")) { try await started.restore(from: replay) }
        _ = await started.stop()
        #expect(H.approvals(await H.allEvents(started)).count == 1)
    }

    @Test func aRestoreWithNobodyAttachedEndsTheSessionAndTouchesNoTransport() async throws {
        // A journal read from disk: no exit in it, and nobody reads or writes the process.
        // It holds an open request and one this host cannot show, which is owed a refusal.
        var records = R.replay("claude/journal-open-approval").records
        records.append(R.record(7, .agentToHost, R.request("x1", subtype: "hook_callback", more: "")))
        let (session, transport) = R.make(replay: nil)
        try await session.restore(from: TransportReplay(records: records, gaps: [], exit: nil))
        let events = await H.allEvents(session)
        let f1 = AgentRequestID(raw: "f1")
        // The request is shown as it was. Nothing was seen to end, so nothing is withdrawn
        // and nothing exited: the events say the broker was lost.
        #expect(H.approvals(events).map(\.id) == [f1])
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { DurableHarness.isExit($0) || H.isTurnEnd($0) || $0 == .approvalCancelled(f1) })
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .deny(message: nil)) }
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(H.input("go")) }
        // Nothing was started, written or stopped: not even the refusal.
        #expect(await session.stop() == ClaudeSession.lostExit)
        #expect(transport.written.isEmpty && transport.replayCalls == 0)
        // A journal that has its exit keeps it.
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        let (ended, _) = R.make(replay: nil)
        try await ended.restore(from: TransportReplay(records: records, gaps: [], exit: exit))
        #expect(await H.allEvents(ended).last == .exited(exit))
    }

    @Test func aRestoreByItselfThatFailsEndsTheSession() async {
        // Only how the process ended is known: the broker could not start it.
        let exit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "\u{1B}[31mno such file")
        let (session, transport) = R.make(replay: nil)
        await #expect(throws: AgentFailure.handshakeFailed("journal has no handshake")) {
            try await session.restore(from: TransportReplay(records: [], gaps: [], exit: exit))
        }
        #expect(await H.allEvents(session) == [.exited(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "no such file"))])
        // A journal that says the session must not run: it does not, and no task stops a
        // transport that was never started.
        let key = replay([(.agentToHost, R.initLine(key: "ANTHROPIC_API_KEY")), (.agentToHost, R.request("f1"))])
        let (keyed, untouched) = R.make(replay: nil)
        await #expect(throws: AgentFailure.apiKeyInUse) { try await keyed.restore(from: key) }
        let events = await H.allEvents(keyed)
        #expect(H.approvals(events).isEmpty && events.last == .notice(.warning("broker-lost")))
        #expect(await keyed.stop() == ClaudeSession.lostExit)
        #expect(transport.stopCalls == 0 && untouched.written.isEmpty)
    }

    @Test func aRecordDeliveredTwiceOrOutOfOrderIsFoldedOnce() async throws {
        let whole = R.replay("claude/journal-open-approval")
        let clean = try await R.events(replay: whole)
        let doubled = TransportReplay(records: whole.records + whole.records, gaps: [], exit: nil)
        #expect(try await R.events(replay: doubled) == clean)
        let shuffled = TransportReplay(records: whole.records.reversed(), gaps: [], exit: nil)
        #expect(try await R.events(replay: shuffled) == clean)
        #expect(H.approvals(clean).count == 1)
    }

    // MARK: Requests nobody saw

    @Test func aRequestNobodyAnsweredIsRefusedOnceAfterTheRestore() async throws {
        // The first host was gone when the process asked for something Octopod does not
        // handle. It still waits: the restore owes it a "no", and never an allow.
        let (session, transport) = R.make(replay: replay([(.agentToHost, R.request("x1", subtype: "hook_callback", more: ""))]))
        try await session.start()
        await H.eventually("the refusal") { transport.written.count == 1 }
        #expect(transport.written.first?["response"] == ["subtype": "error", "request_id": "x1", "error": .string(ClaudeOutbound.refusalText)])
        _ = await session.stop()
        #expect(transport.written.count == 1)
        #expect(H.warnings(await H.allEvents(session)) == ["unsupported-request"])
    }

    @Test func aRefusalThatIsInTheJournalIsNotWrittenAgain() async throws {
        let refused = #"{"response":{"error":"Octopod does not handle this request.","request_id":"x1","subtype":"error"},"type":"control_response"}"#
        let (session, transport) = R.make(replay: replay([
            (.agentToHost, R.request("x1", subtype: "hook_callback", more: "")), (.hostToAgent, refused),
        ]))
        try await session.start()
        // Refusals are written in order: once a request refused now has its answer, one the
        // restore owed would have been written before it.
        transport.send(R.request("probe", subtype: "hook_callback", more: ""))
        await H.eventually("the probe's refusal") { !transport.written.isEmpty }
        #expect(transport.written.map { $0["response"]?["request_id"] } == ["probe"])
        _ = await session.stop()
    }

    @Test func aSecondRequestUnderAnOpenIdIsDeniedAfterTheRestoreAndTheFirstWithdrawn() async throws {
        let (session, transport) = R.make(replay: replay([
            (.agentToHost, R.initLine()), (.agentToHost, R.request("f1")), (.agentToHost, R.request("f1")),
        ]))
        try await session.start()
        await H.eventually("the denial") { transport.written.count == 1 }
        #expect(transport.written.first?["response"]?["response"]?["behavior"] == "deny")
        await H.eventually("the denial is noted") { await session.answeredRequests.contains(AgentRequestID(raw: "f1")) }
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 1)
    }

    @Test func manyRequestsWithoutAnAnswerDoNotEndTheSession() async throws {
        // A process that asked 150 times while no host was attached has not stopped reading:
        // the session lives. The bound is on what a fold keeps, 128 refusals.
        let asked = (0..<150).map {
            (JournalRecord.Direction.agentToHost, R.request("x\($0)", subtype: "hook_callback", more: ""))
        }
        let (session, transport) = R.make(replay: replay(asked))
        try await session.start()
        await H.eventually("the refusals") { transport.written.count == ClaudeSession.maxOwedRefusals }
        // In the order the requests came, each once.
        #expect(transport.written.map { $0["response"]?["request_id"]?.stringValue } == (0..<128).map { "x\($0)" })
        #expect(try await session.send(H.input("go")) == .startedTurn)
        _ = await session.stop()
        // The user is told once that requests got no answer.
        #expect(H.warnings(await H.allEvents(session)).filter { $0 == "unanswerable-request" }.count == 1)
        #expect(transport.stopCalls == 1)
    }

    @Test func aRequestAskedTwiceInTheJournalIsOwedOneRefusal() async throws {
        let twice = [(JournalRecord.Direction.agentToHost, R.request("x1", subtype: "hook_callback", more: ""))]
        let (session, transport) = R.make(replay: replay(twice + twice))
        try await session.start()
        transport.send(R.request("probe", subtype: "hook_callback", more: ""))
        await H.eventually("the probe's refusal") { transport.written.count >= 2 }
        #expect(transport.written.map { $0["response"]?["request_id"] } == ["x1", "probe"])
        _ = await session.stop()
    }

    // MARK: A journal that says the session must not run

    @Test func anApiKeyInTheJournalStopsTheSession() async {
        let (session, transport) = R.make(replay: replay([
            (.hostToAgent, R.userLine()), (.agentToHost, R.request("x1", subtype: "hook_callback", more: "")),
            (.agentToHost, R.initLine(key: "ANTHROPIC_API_KEY")), (.agentToHost, R.request("f1")),
        ]))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        let events = await H.allEvents(session)
        // Not even the refusal the first request was owed is written to a session that is
        // stopped. Nothing the process wrote after that init is shown or can be answered.
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
        #expect(H.approvals(events).isEmpty)
        await #expect(throws: AgentFailure.apiKeyInUse) {
            try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
        }
    }

    @Test func aHandshakeTheFirstHostWouldHaveRefusedIsRefusedAgain() async {
        let old = #"{"type":"control_response","response":{"subtype":"success","request_id":"octopod_1","response":{"account":{"subscriptionType":"Claude Ultra","apiProvider":"firstParty"},"claude_code_version":"2.0.9"}}}"#
        let records = [R.record(1, .hostToAgent, R.initialize), R.record(2, .agentToHost, old)]
        let (session, transport) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil))
        await #expect(throws: AgentFailure.versionUnsupported(found: "2.0.9", supported: "2.1.332 or newer")) { try await session.start() }
        #expect(transport.stopCalls == 1)
    }

    @Test func onlyTheAnswerToTheJournaledInitializeIsTheHandshake() async {
        // A reply to another id, and one that came before any `initialize` was written.
        let stray = #"{"type":"control_response","response":{"subtype":"success","request_id":"octopod_9","response":\#(H.reply)}}"#
        for records in [
            [R.record(1, .agentToHost, R.initialized), R.record(2, .hostToAgent, R.initialize)],
            [R.record(1, .hostToAgent, R.initialize), R.record(2, .agentToHost, stray)],
        ] {
            let (session, _) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil))
            await #expect(throws: AgentFailure.handshakeFailed("journal has no handshake")) { try await session.start() }
        }
    }

    // MARK: The transport

    @Test func aTransportWithNothingToReplayShakesHandsAsBefore() async throws {
        // A broker that just launched the process: `replay()` is nil.
        let (session, transport) = R.make(replay: nil)
        let starting = Task { try await session.start() }
        await H.eventually("initialize") { transport.written.count == 1 }
        #expect(transport.written.first?["request"]?["subtype"] == "initialize")
        transport.send(R.initialized)
        try await starting.value
        #expect(transport.replayCalls == 1)
        _ = await session.stop()
        #expect(await H.firstEvent(session) == .ready(H.ready))
    }

    @Test func theLiveStreamGoesOnAfterTheLastRecord() async throws {
        let (session, transport) = R.make(replay: "claude/journal-mid-turn")
        try await session.start()
        // The rest of the reply arrives live: it joins the pieces the journal held.
        transport.send(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"!"}},"parent_tool_use_id":null}"#)
        transport.send(#"{"type":"assistant","message":{"id":"msg_01","type":"message","role":"assistant","content":[{"type":"text","text":"hi!"}]},"parent_tool_use_id":null}"#)
        transport.send(R.result)
        let events = await H.events(session, until: H.isTurnEnd)
        let pieces = events.compactMap { event -> String? in if case .textDelta("msg_01:t0", let text) = event { text } else { nil } }
        #expect(pieces == ["h", "i", "!"])
        // The complete line is read by the host's clock, the journaled ones were not.
        #expect(events.contains(.item(TimelineItem(id: "msg_01:t0", at: R.hostTime, kind: .assistantText(text: "hi!")))))
        #expect(events.last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(events.count { H.isTurnStart($0) } == 1)
        // The session is idle now: the next message starts a turn.
        #expect(try await session.send(H.input("next")) == .startedTurn)
        _ = await session.stop()
    }

    @Test func aReplayThatNeverComesFailsTheStartAndStopsTheTransport() async {
        let (session, transport) = R.make(replay: R.replay("claude/journal-idle"), held: true, timeout: .milliseconds(30))
        await #expect(throws: AgentFailure.timedOut("replay")) { try await session.start() }
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
        // Nothing of the journal was folded: the stream holds the end and nothing else.
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
    }

    @Test func aStopWhileTheReplayIsAwaitedStands() async {
        let (session, transport) = R.make(replay: R.replay("claude/journal-open-approval"), held: true)
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("the replay is asked for") { transport.replayCalls == 1 }
        // Stopping the transport lets the replay through, too late.
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(await starting.value == .notRunning)
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
        #expect(transport.written.isEmpty)
    }

    // MARK: The parts

    @Test func aWriteThatAStopForCauseReleasesFailsWithTheCause() async throws {
        // A write is stuck. The session is then stopped for an API key, and the stop lets
        // the write go: its caller is told why the session ended, not just that it did.
        let transport = HandTransport()
        let session = try await H.started(transport, writeTimeout: .seconds(30))
        transport.block()
        let applying = Task { await H.failure { try await session.apply(.model("opus")) } }
        await H.eventually("the write is stuck") { transport.stuckWrites == 1 }
        transport.send(R.initLine(key: "ANTHROPIC_API_KEY"))
        #expect(await applying.value == .apiKeyInUse)
        #expect(transport.stopCalls == 1)
    }

    @Test func onlySoManyWrittenMessagesAreWaitedFor() async throws {
        // A journal of messages the process never named, one of them with an image.
        var sent = (0..<(ClaudeSentMessages.limit + 5)).map { n in
            (JournalRecord.Direction.hostToAgent, R.userLine("m\(n)", id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", n + 1))!))
        }
        let pictured = #"{"message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}},{"type":"text","text":"look"}],"role":"user"},"type":"user","uuid":"00000000-0000-4000-8000-0000000000a2"}"#
        sent.insert((.hostToAgent, pictured), at: 0)
        let (session, transport) = R.make(replay: replay(sent))
        try await session.start()
        #expect(await session.unacked.count == ClaudeSentMessages.limit)
        #expect(await session.unacked[R.second] == 0)
        #expect(!(await session.mayCheckpoint) && transport.written.isEmpty)
        _ = await session.stop()
    }

    @Test func anIdTheProcessUsesAgainIsOpenAgain() async throws {
        // `f1` was asked and answered, and then asked again: the second request has no answer.
        let allow = #"{"response":{"request_id":"f1","response":{"behavior":"deny","message":"no"},"subtype":"success"},"type":"control_response"}"#
        let (session, transport) = R.make(replay: replay([
            (.hostToAgent, R.userLine()), (.agentToHost, R.initLine()), (.agentToHost, R.request("f1")), (.hostToAgent, allow),
            (.agentToHost, R.request("f1")),
        ]))
        try await session.start()
        let f1 = AgentRequestID(raw: "f1")
        #expect(await session.openRequests == [f1])
        #expect(await session.answeredRequests.isEmpty)
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.written.count == 1)
        _ = await session.stop()
        #expect(H.approvals(await H.allEvents(session)).count == 2)
    }

    @Test func onlyTheMostRecentIdsAreRemembered() {
        var ids = RecentIds(limit: 3)
        for id in ["a", "b", "b", "c", "d"] { ids.insert(id) }
        #expect(ids.all == ["b", "c", "d"])
        #expect(!ids.contains("a") && ids.contains("b"))
        ids.remove("c")
        ids.remove("zz")
        #expect(ids.all == ["b", "d"] && !ids.contains("c"))
        ids.insert("a")
        #expect(ids.all == ["b", "d", "a"])
    }

    @Test func reservedRequestIdsAreNeverGivenOutAgain() {
        var correlator = ControlCorrelator()
        correlator.reserve("octopod_41")
        correlator.reserve("octopod_7")
        #expect(correlator.next() == "octopod_42")
        for other in ["f1", "octopod_", "octopod_x", "octopod_-1", "octopod_1.5", "", "OCTOPOD_99"] {
            correlator.reserve(other)
        }
        #expect(correlator.next() == "octopod_43")
        correlator.reserve(through: 10)
        #expect(correlator.next() == "octopod_44")
        correlator.reserve(through: .max)
        #expect(correlator.next() == "octopod_\((1 << 53) + 1)")
    }

    @Test func aNoticeRowsIdComesFromItsLineAlone() {
        func id(_ json: String) -> String? {
            var mapper = ClaudeEventMapper(sessionId: "s1") { _ in false }
            // Other rows came first: they change nothing.
            _ = mapper.map(ClaudeInbound.decode(Data(R.compacted("00000000-0000-4000-8000-0000000000c9").utf8))!, at: R.hostTime)
            return mapper.map(ClaudeInbound.decode(Data(json.utf8))!, at: R.hostTime)
                .compactMap { if case .item(let item) = $0 { item.id } else { nil } }.first
        }
        #expect(id(R.compacted("00000000-0000-4000-8000-0000000000C1")) == "notice:claude:00000000-0000-4000-8000-0000000000c1")
        // Without a usable uuid the id is a digest of the line, whatever the order of its members.
        let plain = id(#"{"type":"system","subtype":"compact_boundary","compact_metadata":{"pre_tokens":9,"post_tokens":4}}"#)
        #expect(plain == id(#"{"compact_metadata":{"post_tokens":4,"pre_tokens":9},"subtype":"compact_boundary","type":"system"}"#))
        #expect(plain != id(#"{"type":"system","subtype":"compact_boundary","compact_metadata":{"pre_tokens":9,"post_tokens":5}}"#))
        #expect(plain != id(#"{"type":"system","subtype":"compact_boundary","uuid":"../../x","compact_metadata":{"pre_tokens":9,"post_tokens":4}}"#))
        #expect(plain?.hasPrefix("notice:claude:") == true && plain?.count == "notice:claude:".count + 16)
    }

    // MARK: Hostile records

    @Test func aRecordThatIsNotALineOfTheProtocolChangesNothing() async throws {
        let clean = try await R.events(replay: R.replay("claude/journal-open-approval"))
        var records = R.replay("claude/journal-open-approval").records
        let hostile: [(JournalRecord.Direction, Data)] = [
            (.hostToAgent, Data()), (.hostToAgent, Data([0xFF, 0xFE, 0x00])), (.hostToAgent, Data(#"{"type":"result"}"#.utf8)),
            (.hostToAgent, Data(#"{"type":"user","uuid":"-rf","message":{"role":"user","content":"x"}}"#.utf8)),
            (.hostToAgent, Data(#"{"type":"control_response","response":{"subtype":"success","request_id":"","response":{"behavior":"allow"}}}"#.utf8)),
            (.hostToAgent, Data(#"{"type":"control_request","request_id":"\u001B[2J","request":{"subtype":"initialize"}}"#.utf8)),
            (.hostToAgent, Data(repeating: UInt8(ascii: "["), count: 100_000)),
            (.agentToHost, Data()), (.agentToHost, Data("🧨\u{202E}".utf8)),
        ]
        for (offset, line) in hostile.enumerated() {
            records.append(JournalRecord(seq: Int64(100 + offset), direction: line.0, at: R.time(100), id: nil, line: line.1))
        }
        let log = SessionLog()
        let (session, transport) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil), log: log)
        try await session.start()
        // The request is still open, and still answerable.
        try await session.answer(AgentRequestID(raw: "f1"), with: .deny(message: nil))
        #expect(transport.written.count == 1)
        _ = await session.stop()
        let events = await H.allEvents(session)
        // Stopping the clean session withdrew the request; this one had answered it.
        #expect(events == clean.filter { $0 != .approvalCancelled(AgentRequestID(raw: "f1")) })
        // The log counts them and never holds a line.
        #expect(log.lines.contains { $0.contains("replay-unread=7") && $0.contains("undecodable=2") })
        #expect(!log.lines.contains { $0.contains("-rf") || $0.contains("🧨") })
    }

    @Test func anOutRecordCanCloseARequestAndNeverAnswerOne() async throws {
        // A journal file could be edited by this user. An `out` record that says "allow"
        // is not written anywhere: it only means the request is no longer open here.
        let allow = #"{"response":{"request_id":"f1","response":{"behavior":"allow"},"subtype":"success"},"type":"control_response"}"#
        let (session, transport) = R.make(replay: replay([
            (.agentToHost, R.initLine()), (.agentToHost, R.request("f1")), (.hostToAgent, allow),
        ]))
        try await session.start()
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.isEmpty)
    }

    @Test func theLogOfARestoreHoldsCountsOnly() async throws {
        let log = SessionLog()
        let whole = R.replay("claude/journal-idle")
        let (session, _) = R.make(replay: TransportReplay(records: whole.records, gaps: [20...29], drops: [JournalDrop(seq: 30, bytes: 1)], exit: nil), log: log)
        try await session.start()
        #expect(log.lines.contains("claude session s1: restored: records=14 gaps=1 drops=1 lost=0"))
        #expect(!log.lines.contains { $0.contains("Reply with") || $0.contains("example-skill") })
        _ = await session.stop()
    }

    // MARK: The fixtures

    @Test func theJournalFixturesNameNoPersonalData() throws {
        for fixture in R.fixtures {
            let replay = R.replay(fixture)
            for record in replay.records {
                // A record's line is Base64 in the file, so the folder's own scan cannot read it.
                let text = String(decoding: record.line, as: UTF8.self)
                #expect(!text.contains(NSHomeDirectory()), "\(fixture) record \(record.seq) names the real home")
                for (pattern, what) in AgentScriptTests.personalPatterns {
                    #expect(text.range(of: pattern, options: .regularExpression) == nil, "\(fixture) record \(record.seq) holds \(what)")
                }
            }
            #expect(replay.records.map(\.seq) == Array(1...Int64(replay.records.count)))
            #expect(replay.records.first?.direction == .hostToAgent)
        }
    }
}
