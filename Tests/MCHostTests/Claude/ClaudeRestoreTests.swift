import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C5: a session whose process outlived the app is restored from the journal. Nothing is
/// written to the process, the state is the one a host that never left would have, and an
/// open request is shown again and never answered by the restore.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeRestoreTests {
    private typealias H = SessionHarness
    private typealias R = RestoreHarness
    private let f1 = AgentRequestID(raw: "f1")
    private let completed = TurnEnd(outcome: .completed, startedByAgent: false)

    @Test func restoringWritesNothingToTheAgent() async throws {
        let (session, transport) = R.make(replay: "claude/journal-mid-turn")
        try await session.start()
        // No second initialize, nothing re-sent.
        #expect(transport.written.isEmpty)
        #expect(transport.replayCalls == 1)
        // The turn the journal left running is still running: a message joins it.
        #expect(try await session.send(H.input("and then?")) == .injected)
        #expect(transport.written.count == 1)
    }

    @Test(arguments: RestoreHarness.fixtures)
    func theRestoredStateIsTheLiveOne(_ fixture: String) async throws {
        // The same lines fed live and fed as a replay produce the same events (ids, order,
        // text). The live session read each line at its record's time; the restored one has
        // a clock that shows another day, so its times can only be the records' own.
        let restored = try await R.events(replay: fixture)
        #expect(restored == (try await R.events(live: fixture)))
        #expect(restored.count >= 4)
        let times = restored.compactMap { if case .item(let item) = $0 { item.at } else { nil } }
        #expect(!times.isEmpty && times.allSatisfy { $0 < R.hostTime })
    }

    @Test func aMessageIsShownAtItsRecordsTime() async throws {
        let events = try await R.events(replay: "claude/journal-idle")
        let texts = events.compactMap { event -> TimelineItem? in if case .item(let item) = event { item } else { nil } }
        // Record 7 is the echo of the user's message, record 12 the complete reply.
        #expect(texts.map(\.at) == [R.time(7), R.time(12)])
        #expect(texts.map(\.kind) == [.userMessage(text: "Reply with the word hi"), .assistantText(text: "hi")])
        #expect(texts.first?.id == R.message.uuidString.lowercased())
    }

    // MARK: Approvals

    @Test func anOpenApprovalIsStillAnswerable() async throws {
        let (session, transport) = R.make(replay: "claude/journal-open-approval")
        try await session.start()
        #expect(await session.openRequests == [f1])
        #expect(await session.answeredRequests.isEmpty)
        try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written.count == 1)
        #expect(await session.openRequests.isEmpty)
        #expect(await session.answeredRequests == [f1])
        // It is the answer to that request, with the input the card showed.
        #expect(transport.written.first?["response"]?["request_id"] == "f1")
        #expect(transport.written.first?["response"]?["response"]
            == ["behavior": "allow", "updatedInput": ["command": "echo hi", "description": "Print hi"]])
        // Once: the request has its answer now.
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(transport.written.count == 1)
    }

    @Test func anOpenApprovalIsShownOnceAndNeverAnsweredByTheRestore() async throws {
        let (session, transport) = R.make(replay: "claude/journal-open-approval")
        try await session.start()
        #expect(transport.written.isEmpty)
        _ = await session.stop()
        let events = await H.allEvents(session)
        let shown = H.approvals(events)
        #expect(shown.map(\.id) == [f1])
        // The card is the one the first host showed: readable, with the tool's own input.
        #expect(shown.first?.readable == true && shown.first?.offersSessionScope == true)
        #expect(shown.first?.kind == .tool(name: "Bash", input: ["command": "echo hi", "description": "Print hi"]))
        // Stopping wrote an interrupt and no answer.
        #expect(transport.written.allSatisfy { $0["type"] == "control_request" })
    }

    @Test func anAnswerThatDoesNotFitARestoredRequestIsStillRefused() async throws {
        let (session, transport) = R.make(replay: "claude/journal-open-approval")
        try await session.start()
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) {
            try await session.answer(f1, with: .answers([]))
        }
        #expect(transport.written.isEmpty)
        // Still open: a deny goes through.
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.written.first?["response"]?["response"]?["behavior"] == "deny")
    }

    @Test func anApprovalAnsweredBeforeTheRestartIsClosed() async throws {
        let (session, transport) = R.make(replay: "claude/journal-answered-approval")
        try await session.start()
        // The journal holds its answer: that is not the same as a request nobody ever sent.
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(f1, with: .deny(message: nil)) }
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        }
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: "f2"), with: .deny(message: nil))
        }
        #expect(transport.written.isEmpty)
        // What an engine needs to settle its own records after a restart.
        #expect(await session.openRequests.isEmpty)
        #expect(await session.answeredRequests == [f1])
        // The process ending withdraws nothing: nothing is open.
        _ = await session.stop()
        #expect(!(await H.allEvents(session)).contains(.approvalCancelled(f1)))
    }

    // MARK: Requests of Octopod's

    @Test func newRequestIdsDoNotCollideWithJournaledOnes() async throws {
        // The journal holds `octopod_1` (initialize) and `octopod_2` (set_model).
        let replay = R.replay("claude/journal-mid-turn")
        let journaled = Set(replay.records.filter { $0.direction == .hostToAgent }.compactMap { record in
            (try? JSONDecoder().decode(JSONValue.self, from: record.line))?["request_id"]?.stringValue
        })
        #expect(journaled == ["octopod_1", "octopod_2"])
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        let applying = Task { try await session.apply(.model("haiku")) }
        await H.eventually("set_model") { transport.written.count == 1 }
        let id = try #require(transport.written.first?["request_id"]?.stringValue)
        #expect(!journaled.contains(id))
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":{}}}"#)
        try await applying.value
    }

    @Test func aRequestIdOlderThanTheJournalKeepsIsNotReusedEither() async throws {
        // Records 3 to 40 are gone, and a request of an earlier host may be among them: the
        // next id is above every number the journal gave out.
        let replay = TransportReplay(records: R.journal(), gaps: [3...40], exit: nil)
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        let asking = Task { try? await session.interrupt() }
        await H.eventually("interrupt") { transport.written.count == 1 }
        #expect(transport.written.first?["request_id"] == "octopod_41")
        _ = await session.stop()
        await asking.value
    }

    @Test func aRequestIdNoSessionCouldHaveMadeDoesNotBreakTheNextOnes() async throws {
        let ids = ["octopod_18446744073709551615", "octopod_99999999999999999999999", "octopod_-4", "octopod_", "f1", "octopod_7"]
        let sent = ids.map { (JournalRecord.Direction.hostToAgent, R.request($0, subtype: "interrupt", more: "")) }
        let (session, transport) = R.make(replay: TransportReplay(records: R.journal(sent), gaps: [], exit: nil))
        try await session.start()
        let asking = Task { try? await session.interrupt() }
        await H.eventually("interrupt") { transport.written.count == 1 }
        // The counter stops at 2^53, the last number a journal has.
        #expect(transport.written.first?["request_id"] == "octopod_9007199254740993")
        _ = await session.stop()
        await asking.value
    }

    // MARK: Gaps

    @Test func aGapInDeltasIsHarmless() async throws {
        // The ring dropped every streamed piece of the reply (records 8 to 11 and 13).
        let whole = R.replay("claude/journal-idle")
        let kept = whole.records.filter { ![8, 9, 10, 11, 13].contains($0.seq) }
        let events = try await R.events(replay: TransportReplay(records: kept, gaps: [8...11, 13...13], exit: nil))
        let reply = events.filter { if case .item(let item) = $0 { item.kind == .assistantText(text: "hi") } else { false } }
        #expect(reply.count == 1)
        #expect(!events.contains { if case .textDelta = $0 { true } else { false } })
        #expect(events.contains(.turnEnded(completed)))
        // A gap is not a loss: the complete line says what the pieces said.
        #expect(H.warnings(events).isEmpty)
    }

    @Test func aPieceAfterAGapIsNotPutIntoAnEarlierMessage() async throws {
        // `message_stop` of msg_01 and `message_start` of the next message are gone. The
        // piece that follows names no message: it must not be added to msg_01's text.
        let piece = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}},"parent_tool_use_id":null}"#
        let whole = R.replay("claude/journal-mid-turn").records
        let replay = TransportReplay(records: whole + [R.record(20, .agentToHost, piece)], gaps: [14...19], exit: nil)
        let events = try await R.events(replay: replay)
        let pieces = events.compactMap { if case .textDelta(_, let text) = $0 { text } else { nil } }
        #expect(pieces == ["h", "i"])
    }

    @Test func aGapBeforeTheFirstKeptInitDoesNotFailTheConversationCheck() async throws {
        // After `/clear` a turn names a new conversation. With the first init cut away, the
        // first one the journal keeps is not the first the process wrote.
        let other = "00000000-0000-4000-8000-0000000000e2"
        let later = [R.record(41, .agentToHost, R.initLine(session: other))]
        let (session, _) = R.make(replay: TransportReplay(records: R.journal() + later, gaps: [3...40], exit: nil))
        try await session.start()
        #expect(try await session.send(H.input("go")) == .injected)
        // Without a gap that init is the first, and must name the launched conversation.
        let whole = TransportReplay(records: R.journal([(.agentToHost, R.initLine(session: other))]), gaps: [], exit: nil)
        let (strict, transport) = R.make(replay: whole)
        await #expect(throws: AgentFailure.handshakeFailed("conversation mismatch")) { try await strict.start() }
        #expect(transport.stopCalls == 1)
    }

    @Test func aClearInTheJournalMayBeAnsweredByANewConversation() async throws {
        // `/clear` as the first message: the first init names the conversation it began.
        let other = "00000000-0000-4000-8000-0000000000e2"
        let cleared = TransportReplay(records: R.journal([(.hostToAgent, R.userLine("/clear")), (.agentToHost, R.initLine(session: other))]), gaps: [], exit: nil)
        let (session, _) = R.make(replay: cleared)
        try await session.start()
        #expect(await session.mapper.conversation == other)
        _ = await session.stop()
        // Any other message there, and the init must name the launched one.
        let plain = TransportReplay(records: R.journal([(.hostToAgent, R.userLine("clear")), (.agentToHost, R.initLine(session: other))]), gaps: [], exit: nil)
        await #expect(throws: AgentFailure.handshakeFailed("conversation mismatch")) { try await R.make(replay: plain).0.start() }
    }

    @Test func aNoticeRowHasTheSameIdLiveAndRestoredOverAGap() async throws {
        // Two turns, each compacted. A host that never left read both; a host that came back
        // after a checkpoint has only the second turn. The second row must be the same row.
        let a = "00000000-0000-4000-8000-0000000000c1", b = "00000000-0000-4000-8000-0000000000c2"
        let whole = R.journal([
            (.hostToAgent, R.userLine()), (.agentToHost, R.initLine()), (.agentToHost, R.compacted(a)), (.agentToHost, R.result),
            (.hostToAgent, R.userLine("again", id: R.second)), (.agentToHost, R.initLine()), (.agentToHost, R.compacted(b)),
        ])
        let live = try await R.events(live: TransportReplay(records: whole, gaps: [], exit: nil))
        let kept = whole.filter { $0.seq <= 2 || $0.seq >= 7 }
        let restored = try await R.events(replay: TransportReplay(records: kept, gaps: [3...6], exit: nil))
        func rows(_ events: [AgentEvent]) -> [TimelineItem] {
            events.compactMap { if case .item(let item) = $0 { item } else { nil } }
        }
        #expect(rows(live).map(\.id) == ["notice:claude:\(a)", "notice:claude:\(b)"])
        #expect(rows(restored) == [rows(live)[1]])
        // And with nothing cut, everything is the same.
        #expect(try await R.events(replay: TransportReplay(records: whole, gaps: [], exit: nil)) == live)
    }

    // MARK: The end

    @Test func aReplayThatEndsInAnExitIsADeadSession() async throws {
        let (session, transport) = R.make(replay: "claude/journal-exited")
        try await session.start()
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(H.input("hello?")) }
        #expect(transport.written.isEmpty)
        let events = await H.allEvents(session)
        let exit = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")
        #expect(events.suffix(2) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit)])
        // The journal's exit stands, whatever the transport says when it is stopped.
        #expect(await session.stop() == exit)
        #expect(H.warnings(events).isEmpty)
    }

    @Test func anExitWithAnOpenRequestWithdrawsIt() async throws {
        let ended = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        let open = R.replay("claude/journal-open-approval")
        let (session, _) = R.make(replay: TransportReplay(records: open.records, gaps: [], exit: ended))
        try await session.start()
        let events = await H.allEvents(session)
        #expect(H.approvals(events).map(\.id) == [f1])
        #expect(events.suffix(3) == [
            .approvalCancelled(f1), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(ended),
        ])
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .deny(message: nil)) }
    }

    @Test func aReplayWithoutItsHandshakeIsRefused() async {
        let (session, transport) = R.make(replay: .init(records: [], gaps: [1...9], exit: nil))
        await #expect(throws: AgentFailure.handshakeFailed("journal has no handshake")) { try await session.start() }
        // A process nobody can drive is stopped, as after any failed start.
        #expect(transport.stopCalls == 1)
        #expect(transport.written.isEmpty)
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(H.input("go")) }
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
    }

    @Test func turnEndsWithNothingOpenAreCheckpoints() {
        #expect(ClaudeLaunch.isCheckpoint(.turnEnded(completed), openApprovals: 0))
        #expect(!ClaudeLaunch.isCheckpoint(.turnEnded(completed), openApprovals: 1))
        // However the turn ended, the session is idle after it.
        #expect(ClaudeLaunch.isCheckpoint(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: true)), openApprovals: 0))
        // A count that makes no sense is "some are open".
        #expect(!ClaudeLaunch.isCheckpoint(.turnEnded(completed), openApprovals: -1))
        for event in [AgentEvent.turnStarted(id: nil), .notice(.compacting), .approvalCancelled(f1), .metrics(SessionMetrics(model: nil, contextUsedPercent: nil, costUSD: nil))] {
            #expect(!ClaudeLaunch.isCheckpoint(event, openApprovals: 0))
        }
    }

    @Test func onlyStreamedPiecesAreEphemeral() {
        #expect(ClaudeLaunch.ephemeralPrefixes == [Data(#"{"type":"stream_event""#.utf8)])
        // In a recorded journal exactly the `stream_event` lines of the process match.
        let records = R.replay("claude/journal-idle").records
        let ephemeral = records.filter { record in ClaudeLaunch.ephemeralPrefixes.contains { record.line.starts(with: $0) } }
        #expect(ephemeral.map(\.seq) == [8, 9, 10, 11, 13])
        #expect(ephemeral.allSatisfy { $0.direction == .agentToHost })
    }
}
