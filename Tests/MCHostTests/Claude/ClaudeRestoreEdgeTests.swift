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
        let (session, transport) = R.make(replay: nil)
        try await session.restore(from: replay)
        await #expect(throws: AgentFailure.refused("already started")) { try await session.restore(from: replay) }
        await #expect(throws: AgentFailure.refused("already started")) { try await session.start() }
        #expect(transport.written.isEmpty && transport.stopCalls == 0)
        _ = await session.stop()
        #expect(H.approvals(await H.allEvents(session)).count == 1)
        // A session that was started is not restored over either.
        let (started, _) = R.make(replay: replay)
        try await started.start()
        await #expect(throws: AgentFailure.refused("already started")) { try await started.restore(from: replay) }
        _ = await started.stop()
        #expect(H.approvals(await H.allEvents(started)).count == 1)
    }

    @Test func aRestoreByItselfThatFailsStopsTheSession() async {
        // Only how the process ended is known: the broker could not start it.
        let exit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "\u{1B}[31mno such file")
        let (session, _) = R.make(replay: nil)
        await #expect(throws: AgentFailure.handshakeFailed("journal has no handshake")) {
            try await session.restore(from: TransportReplay(records: [], gaps: [], exit: exit))
        }
        #expect(await H.allEvents(session) == [.exited(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "no such file"))])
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
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: "f1"), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 1)
    }

    @Test func tooManyRequestsNobodyAnsweredEndTheSession() async {
        let asked = (0..<(ClaudeSession.maxQueuedRefusals + 1)).map {
            (JournalRecord.Direction.agentToHost, R.request("x\($0)", subtype: "hook_callback", more: ""))
        }
        let (session, transport) = R.make(replay: replay(asked))
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.start() }
        #expect(transport.stopCalls == 1)
        // Not one of them was answered, with anything.
        #expect(transport.written.isEmpty)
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

    @Test func skippingMovesTheNoticeCounterForwardOnly() {
        var mapper = ClaudeEventMapper(sessionId: "s1") { _ in false }
        let compacted = ClaudeInbound.system(subtype: "compact_boundary", .object([:]))
        func nextId() -> String? {
            mapper.map(compacted, at: R.hostTime).compactMap { if case .item(let item) = $0 { item.id } else { nil } }.first
        }
        mapper.skipped(upTo: 40)
        #expect(nextId() == "notice:claude:41")
        mapper.skipped(upTo: 3)
        mapper.skipped(upTo: -9)
        #expect(nextId() == "notice:claude:42")
        mapper.skipped(upTo: .max)
        #expect(nextId() == "notice:claude:\((1 << 53) + 1)")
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
        await #expect(throws: AgentFailure.refused("unknown request")) {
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
