import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5, the edges: journals that lost lines, journals that were cut, hostile and odd records,
/// handshakes a live start would have refused, and the transport's side of a restore.
@Suite(.timeLimit(.minutes(2)))
struct CodexRestoreEdgeTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private static let incomplete = AgentEvent.notice(.warning(CodexSession.incompleteHistoryWarning))
    private static let noHandshake = AgentFailure.handshakeFailed("journal has no handshake")
    private static let midTurn = "codex/journal-mid-turn"

    private static func note(_ method: String, _ params: JSONValue) -> JSONValue {
        ["method": .string(method), "params": params]
    }

    /// An agent message of `turn`, complete.
    private static func message(_ id: String, _ text: String, turn: String, thread: String = CodexHarness.thread) -> JSONValue {
        note("item/completed", [
            "item": ["type": "agentMessage", "id": .string(id), "text": .string(text)], "threadId": .string(thread), "turnId": .string(turn),
        ])
    }

    private static func turnEnd(_ turn: String, status: String = "completed") -> JSONValue {
        note("turn/completed", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn), "status": .string(status)]])
    }

    private static func turnStart(_ turn: String) -> JSONValue {
        note("turn/started", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn), "status": "inProgress"]])
    }

    /// A request app-server waits on and Octopod does not show.
    private static func unsupported(_ id: Int) -> JSONValue {
        ["id": .number(Double(id)), "method": "execCommandApproval", "params": ["command": ["true"]]]
    }

    private static func turns(_ events: [AgentEvent]) -> [AgentEvent] {
        events.filter {
            switch $0 {
            case .turnStarted, .turnEnded: true
            default: false
            }
        }
    }

    /// The trusted handshake (18 records), then `tail` numbered from `from`, with the
    /// numbers between as a gap.
    private static func cut(after head: Int = 18, of fixture: String = midTurn, from: Int64 = 101, _ tail: [JSONValue]) -> TransportReplay {
        let kept = R.head(fixture, head)
        let added = tail.enumerated().map { R.record(from + Int64($0.offset), .agentToHost, $0.element) }
        return TransportReplay(records: kept + added, gaps: [Int64(head + 1)...(from - 1)], exit: nil)
    }

    // MARK: Lines that are gone

    @Test func aDroppedLineIsShownAsIncompleteHistory() async throws {
        let after = R.record(27, .agentToHost, Self.message("msg-2", "after", turn: "turn-1"))
        let events = try await R.events(replay: TransportReplay(
            records: R.replay(Self.midTurn).records + [after], gaps: [], drops: [JournalDrop(seq: 26, bytes: 9_000_000)], exit: nil))
        // The dropped line is shown where it was, as a live one is, before the line after it.
        let dropped = try #require(events.firstIndex(of: .notice(.oversizedLine(9_000_000))))
        let next = try #require(events.firstIndex { $0.codexItem?.kind == .assistantText(text: "after") })
        #expect(dropped < next)
        #expect(events.count { $0 == Self.incomplete } == 1)
    }

    @Test func aDropWithANegativeLengthIsShownAsZero() async throws {
        let replay = R.replay(Self.midTurn, then: [], drops: [JournalDrop(seq: 26, bytes: -4), JournalDrop(seq: 27, bytes: 7)])
        let events = try await R.events(replay: replay)
        #expect(events.contains(.notice(.oversizedLine(0))) && events.contains(.notice(.oversizedLine(7))))
        #expect(events.count { $0 == Self.incomplete } == 1)
    }

    @Test func linesLostAtTheEndAreShownAsIncompleteHistory() async throws {
        let lost = AgentExit(status: nil, signal: 15, reason: .requested, stderrTail: "", lost: 3)
        let events = try await R.events(replay: R.replay(Self.midTurn, then: [], exit: lost))
        #expect(events.count { $0 == Self.incomplete } == 1)
        // The warning comes before the end, and the exit still says how many lines are gone.
        #expect(events.suffix(3) == [Self.incomplete, .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(lost)])
    }

    @Test(arguments: CodexRestore.fixtures)
    func aCompleteJournalRaisesNoWarning(_ fixture: String) async throws {
        let (session, transport) = R.make(replay: fixture)
        try await session.start()
        transport.live.end(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""))
        let events = await R.allEvents(session)
        #expect(!events.contains(Self.incomplete))
        #expect(!events.contains { if case .notice(.oversizedLine) = $0 { true } else { false } })
    }

    // MARK: Idempotence

    @Test(arguments: CodexRestore.fixtures)
    func restoringTheSameJournalAgainGivesTheSameSessionAndWritesNothing(_ fixture: String) async throws {
        var runs: [[AgentEvent]] = []
        for _ in 0..<2 {
            let (session, transport) = R.make(replay: fixture)
            transport.live.silence()
            try await session.start()
            #expect(transport.written.isEmpty)
            transport.live.end()
            runs.append(await R.allEvents(session))
        }
        #expect(runs[0] == runs[1] && runs[0].count >= 8)
    }

    @Test func aSecondRestoreOfOneSessionIsRefusedAndAddsNothing() async throws {
        let replay = R.replay("codex/journal-open-approval")
        let (session, transport) = R.make(replay: replay)
        transport.live.silence()
        try await session.start()
        await #expect(throws: AgentFailure.refused("already started")) { try await session.restore(from: replay) }
        await #expect(throws: AgentFailure.refused("already started")) { try await session.start() }
        #expect(transport.replayCalls == 1 && transport.written.isEmpty)
        _ = await session.stop()
        let events = await R.allEvents(session)
        #expect(events.compactMap(\.codexApproval).count == 1)
        #expect(events == (try await R.events(replay: replay)))
    }

    @Test func aRecordDeliveredTwiceOrOutOfOrderIsFoldedOnce() async throws {
        let whole = R.replay("codex/journal-answered-approval")
        let doubled = TransportReplay(records: Array(whole.records.reversed()) + whole.records, gaps: [], exit: nil)
        #expect(try await R.events(replay: doubled) == (try await R.events(replay: whole)))
    }

    // MARK: A journal alone

    @Test func aJournalAloneRestoresWithoutTheTransport() async throws {
        let (session, transport) = R.make(replay: nil)
        try await session.restore(from: R.replay("codex/journal-exited"))
        let events = await R.allEvents(session)
        #expect(events.last == .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "thread panicked")))
        #expect(events == (try await R.events(replay: "codex/journal-exited")))
        #expect(transport.replayCalls == 0 && transport.stopCalls == 0 && transport.written.isEmpty)
    }

    @Test func aRestoreByItselfThatFailsEndsTheSessionAndTouchesNoTransport() async {
        let (session, transport) = R.make(replay: nil)
        await #expect(throws: Self.noHandshake) { try await session.restore(from: TransportReplay(records: [], gaps: [], exit: nil)) }
        #expect(transport.stopCalls == 0 && transport.written.isEmpty)
        #expect(await R.allEvents(session) == [.notice(.warning(CodexSession.brokerLostWarning))])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go")) }
    }

    @Test func aJournalAloneWithoutAnExitEndsAsABrokerThatWasLost() async throws {
        let (session, transport) = R.make(replay: nil)
        try await session.restore(from: R.replay("codex/journal-open-approval"))
        let events = await R.allEvents(session)
        // Nothing was seen to end: the broker is lost, nothing is withdrawn, and there is no exit.
        #expect(events.last == .notice(.warning(CodexSession.brokerLostWarning)))
        #expect(!events.contains { event in
            if case .exited = event { return true }
            if case .turnEnded = event { return true }
            return event == .approvalCancelled(R.approval)
        })
        #expect(events.compactMap(\.codexApproval).map(\.id) == [R.approval])
        #expect(transport.stopCalls == 0 && transport.replayCalls == 0 && transport.written.isEmpty)
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(R.approval, with: .deny(message: nil)) }
        // An API key in the journal is thrown, and the session is ended all the same.
        let (billed, _) = R.make(replay: nil)
        let key = Self.journal(replacing: 5, with: ["id": 2, "result": ["account": ["type": "apiKey"]]])
        await #expect(throws: AgentFailure.apiKeyInUse) { try await billed.restore(from: key) }
        #expect(await R.allEvents(billed).last == .notice(.warning(CodexSession.brokerLostWarning)))
    }

    @Test func aSpecNoSessionCanStartFromRestoresNothing() async {
        let transport = CodexReplayedTransport(R.replay(Self.midTurn))
        let session = CodexSession(
            spec: H.spec(conversation: .fork(id: H.thread, at: nil)), transport: transport, clock: { R.hostTime }, log: { _ in })
        await #expect(throws: AgentFailure.unsupported("fork at launch")) { try await session.restore(from: R.replay(Self.midTurn)) }
        #expect(transport.stopCalls == 0)
        #expect(await R.allEvents(session).count == 1)
    }

    @Test func aJournalOfAnotherThreadThanTheOneAskedForIsRefused() async throws {
        let other = "00000000-0000-4000-8000-0000000000ff"
        let (session, _) = R.make(replay: R.replay(Self.midTurn), conversation: .resume(id: other))
        await #expect(throws: AgentFailure.handshakeFailed("thread mismatch")) { try await session.start() }
        // The same thread, asked for by its id, is restored.
        let (same, transport) = R.make(replay: R.replay(Self.midTurn), conversation: .resume(id: H.thread.uppercased()))
        try await same.start()
        #expect(transport.written.isEmpty)
    }

    // MARK: The live stream

    @Test func theLiveStreamGoesOnAfterTheLastRecord() async throws {
        let (session, transport) = R.make(replay: Self.midTurn)
        let events = CodexEvents(session.events)
        try await session.start()
        transport.live.feed(Self.message("msg-1", "done", turn: "turn-1"))
        transport.live.feed(Self.turnEnd("turn-1"))
        // The turn was the user's: the journal holds the `turn/start` that began it.
        #expect(await events.wait { $0.contains(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))) })
        let rows = events.all.compactMap(\.codexItem)
        // A live line has the host's time, a journaled one its record's.
        #expect(rows.last?.kind == .assistantText(text: "done") && rows.last?.at == R.hostTime)
        #expect(rows.first?.at == R.time(22))
        // Idle now: the next message starts a turn.
        #expect(try await session.send(codexInput("next")) == .startedTurn)
        #expect(transport.written.map { $0["method"] } == ["turn/start"])
    }

    @Test func aTurnNobodyAskedForIsTheAgentsAfterARestoreToo() async throws {
        // No `turn/start` in the journal before this turn.
        let replay = TransportReplay(records: R.head(Self.midTurn, 18) + [
            R.record(19, .agentToHost, Self.turnStart("turn-5")), R.record(20, .agentToHost, Self.turnEnd("turn-5")),
        ], gaps: [], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(Self.turns(events) == [.turnStarted(id: "turn-5"), .turnEnded(TurnEnd(outcome: .completed, startedByAgent: true))])
    }

    @Test func anAnswerThatComesAfterTheRestoreIsStillRead() async throws {
        // The journal ends at the `turn/start`, record 19: its answer and its turn come live.
        let log = CodexLog()
        let (session, transport) = R.make(replay: TransportReplay(records: R.head(Self.midTurn, 19), gaps: [], exit: nil), log: log)
        let events = CodexEvents(session.events)
        try await session.start()
        transport.live.feed(["id": 9, "result": ["turn": ["id": "turn-1", "status": "inProgress"]]])
        // The turn the answer names is the one a message joins, before its `turn/started`.
        #expect(await codexEventually { await session.currentTurnId == "turn-1" })
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.first?["params"]?["expectedTurnId"] == "turn-1")
        transport.live.feed(Self.turnStart("turn-1"))
        transport.live.feed(Self.turnEnd("turn-1"))
        #expect(await events.wait { $0.contains(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))) })
        // An answer nobody asked for is still counted as that; the journaled one was not.
        transport.live.feed(["id": 9, "result": [:]])
        transport.live.feed(["id": "s", "result": [:]])
        _ = await session.stop()
        #expect(log.lines.last?.contains("unexpected-response=2") == true)
    }

    @Test func aRefusedTurnStartInTheJournalStartsNoTurnOfTheUsers() async throws {
        let replay = TransportReplay(records: R.head(Self.midTurn, 19) + [
            R.record(20, .agentToHost, ["id": 9, "error": ["code": -32_000, "message": "busy"]]),
            R.record(21, .agentToHost, Self.turnStart("turn-3")), R.record(22, .agentToHost, Self.turnEnd("turn-3")),
        ], gaps: [], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(Self.turns(events).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: true)))
    }

    @Test func aGapOfTheRingDoesNotTakeTheTurnFromTheUser() async throws {
        // Record 19 is a `turn/start` without its answer. A journal is not cut while one
        // waits, so the gap is streamed pieces: the turn that begins after it is the user's.
        let unanswered = TransportReplay(records: R.head(Self.midTurn, 19) + [
            R.record(60, .agentToHost, Self.turnStart("turn-5")), R.record(61, .agentToHost, Self.turnEnd("turn-5")),
        ], gaps: [20...59], exit: nil)
        #expect(Self.turns(try await R.events(replay: unanswered))
            == [.turnStarted(id: "turn-5"), .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))])
        // The same with the answer read before the gap, and the turn it names begun after it.
        let answered = R.record(20, .agentToHost, ["id": 9, "result": ["turn": ["id": "turn-1", "status": "inProgress"]]])
        let named = TransportReplay(records: R.head(Self.midTurn, 19) + [
            answered, R.record(60, .agentToHost, Self.turnStart("turn-1")), R.record(61, .agentToHost, Self.turnEnd("turn-1")),
        ], gaps: [21...59], exit: nil)
        #expect(Self.turns(try await R.events(replay: named)).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        // A journal that ends in the gap: the answered turn is still the one a message joins.
        let (session, _) = R.make(replay: TransportReplay(records: R.head(Self.midTurn, 19) + [answered], gaps: [21...40], exit: nil))
        try await session.start()
        #expect(await session.currentTurnId == "turn-1")
    }

    @Test func aTurnThatWasAnsweredAndIsNotTheOneAfterAGapIsOver() async throws {
        // The `turn/start` was answered with turn-1. After the gap another turn runs: turn-1 is over.
        let answered = R.record(20, .agentToHost, ["id": 9, "result": ["turn": ["id": "turn-1", "status": "inProgress"]]])
        for after in [Self.message("m", "x", turn: "turn-2"), Self.turnStart("turn-2")] {
            let replay = TransportReplay(
                records: R.head(Self.midTurn, 19) + [answered, R.record(60, .agentToHost, after), R.record(61, .agentToHost, Self.turnEnd("turn-2"))],
                gaps: [21...59], exit: nil)
            let (session, _) = R.make(replay: replay)
            let events = CodexEvents(session.events)
            try await session.start()
            #expect(await session.currentTurnId == nil)
            #expect(await events.wait { Self.turns($0).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: true)) })
            _ = await session.stop()
        }
    }

    // MARK: Requests nobody answered

    @Test func aRequestNobodyWasShownIsRefusedOnceAfterTheRestore() async throws {
        let (session, transport) = R.make(replay: R.replay(Self.midTurn, then: [(.agentToHost, Self.unsupported(5))]))
        transport.live.silence()
        try await session.start()
        #expect(await codexEventually { transport.written.count == 1 })
        #expect(transport.written == [["id": 5, "result": ["decision": "denied"]]])
        _ = await session.stop()
        #expect(await R.allEvents(session).compactMap(\.codexApproval).isEmpty)
        #expect(transport.written.count { $0["id"] == 5 } == 1)
    }

    @Test func aRefusalThatIsInTheJournalIsNotWrittenAgain() async throws {
        let replay = R.replay(Self.midTurn, then: [
            (.agentToHost, Self.unsupported(5)), (.agentToHost, ["id": 6, "method": "not/aMethod", "params": [:]]),
            (.hostToAgent, ["id": 5, "result": ["decision": "denied"]]),
            (.hostToAgent, ["id": 6, "error": ["code": -32_601, "message": "not supported by Octopod"]]),
        ])
        let (session, transport) = R.make(replay: replay)
        transport.live.silence()
        try await session.start()
        _ = await session.stop()
        #expect(transport.written.map { $0["method"] } == ["turn/interrupt"])
    }

    @Test func tooManyRequestsNobodyAnsweredAreToldOnceAndNeverEndTheSession() async throws {
        let asked = (0..<CodexSession.maxOwedRefusals + 5).map { (JournalRecord.Direction.agentToHost, Self.unsupported(100 + $0)) }
        let (session, transport) = R.make(replay: R.replay(Self.midTurn, then: asked))
        try await session.start()
        // The first 128 get their "no", in the order they came. The others get none from this host.
        #expect(await codexEventually { transport.written.count == CodexSession.maxOwedRefusals })
        #expect(transport.written.first?["id"] == 100 && transport.written.last?["id"] == 227)
        #expect(transport.written.allSatisfy { $0["result"] == ["decision": "denied"] })
        #expect(try await session.send(codexInput("more")) == .injected)
        _ = await session.stop()
        let events = await R.allEvents(session)
        #expect(events.count { $0 == .notice(.warning(CodexSession.unanswerableRequestWarning)) } == 1)
        #expect(!events.contains(.notice(.warning(CodexSession.unresponsiveWarning))))
    }

    @Test func anOutRecordCanCloseARequestAndNeverOpenOrAnswerOne() async throws {
        let replay = R.replay("codex/journal-open-approval", then: [
            // An answer to a request that is not open, and one whose id cannot be a request's.
            (.hostToAgent, ["id": 77, "result": ["decision": "accept"]]), (.hostToAgent, ["id": "né", "result": [:]]),
            // An error closes the open one as an answer does.
            (.hostToAgent, ["id": 0, "error": ["code": -32_601, "message": "x"]]),
        ])
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        // Both have an answer in the journal; neither is open.
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(AgentRequestID(raw: "77"), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(await session.openRequests.isEmpty)
        #expect(await session.answeredRequests.map(\.raw) == ["77", "0"])
        #expect(transport.written.isEmpty)
    }

    @Test func aRecordThatIsNotALineOfTheProtocolChangesNothing() async throws {
        let junk: [JournalRecord] = [
            JournalRecord(seq: 26, direction: .hostToAgent, at: R.time(26), id: nil, line: Data([0xFF, 0x00, 0x0A])),
            JournalRecord(seq: 27, direction: .agentToHost, at: R.time(27), id: nil, line: Data("\u{1B}[31m not json".utf8)),
            R.record(28, .hostToAgent, ["id": "text", "method": "turn/start", "params": [:]]),
            R.record(29, .hostToAgent, ["method": "initialized"]),
            R.record(30, .hostToAgent, ["id": .number(1.5), "method": "x"]),
        ]
        let whole = R.replay(Self.midTurn)
        let log = CodexLog()
        let (session, transport) = R.make(replay: TransportReplay(records: whole.records + junk, gaps: [], exit: nil), log: log)
        transport.live.silence()
        try await session.start()
        _ = await session.stop()
        #expect(await R.allEvents(session) == (try await R.events(replay: whole)))
        #expect(log.lines.last?.contains("replay-unread=3") == true && log.lines.last?.contains("undecodable=1") == true)
    }

    @Test func onlyTheNewestRequestsOfAnEarlierHostAreRemembered() async throws {
        // 300 requests nobody answered, the last one journaled twice: the 44 with the lowest
        // ids are forgotten.
        let sent = (0..<300).map { (JournalRecord.Direction.hostToAgent, ["id": .number(Double(1_000 + $0)), "method": "thread/read", "params": [:]] as JSONValue) }
        let log = CodexLog()
        let (session, transport) = R.make(replay: R.replay(Self.midTurn, then: sent + sent.suffix(1)), log: log)
        try await session.start()
        #expect(await session.journaled.count == CodexSession.maxJournaledRequests)
        transport.live.feed(["id": 1_000, "result": [:]])
        transport.live.feed(["id": 1_299, "result": [:]])
        transport.live.feed(["id": 1_299, "result": [:]])
        _ = await session.stop()
        #expect(log.lines.last?.contains("unexpected-response=2") == true)
        #expect(await session.journaled.isEmpty)
    }

    // MARK: Handshakes a live start refuses

    /// The trusted journal with record `seq` replaced.
    private static func journal(replacing seq: Int64, with value: JSONValue, more: [(JournalRecord.Direction, JSONValue)] = []) -> TransportReplay {
        let whole = R.replay(midTurn, then: more)
        return TransportReplay(records: whole.records.map { $0.seq == seq ? R.record(seq, $0.direction, value) : $0 }, gaps: [], exit: nil)
    }

    @Test func anApiKeyInTheJournalStopsTheSession() async {
        let (session, transport) = R.make(replay: Self.journal(replacing: 5, with: ["id": 2, "result": ["account": ["type": "apiKey"]]]))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        await #expect(throws: AgentFailure.apiKeyInUse) { _ = try await session.send(codexInput("go")) }
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
        #expect(!(await R.allEvents(session)).contains { if case .ready = $0 { true } else { false } })
    }

    @Test func aSwitchToAnApiKeyLaterInTheJournalStopsTheSessionToo() async {
        let switched = Self.note("account/updated", ["authMode": "apikey"])
        let (session, transport) = R.make(replay: R.replay(Self.midTurn, then: [(.agentToHost, switched), (.agentToHost, Self.message("msg-1", "secret", turn: "turn-1"))]))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.interrupt() }
        #expect(transport.written.isEmpty)
        // Nothing the process wrote after the switch is shown.
        #expect(!(await R.allEvents(session)).contains { $0.codexItem?.kind == .assistantText(text: "secret") })
    }

    @Test func aSignedOutJournalIsRefused() async {
        let (session, _) = R.make(replay: Self.journal(replacing: 5, with: ["id": 2, "result": ["account": .null]]))
        await #expect(throws: AgentFailure.handshakeFailed("not signed in")) { try await session.start() }
        #expect(await R.allEvents(session).first == .notice(.authRequired))
    }

    @Test func anotherCodexVersionInTheJournalIsRefused() async {
        let (session, _) = R.make(replay: Self.journal(replacing: 2, with: ["id": 1, "result": ["userAgent": "octopod/0.180.0"]]))
        await #expect(throws: AgentFailure.versionUnsupported(found: "0.180.0", supported: CodexVersionGate.supported)) { try await session.start() }
    }

    @Test(arguments: [2, 5, 9] as [Int64])
    func aHandshakeStepThatWasRefusedOrIsMissingLeavesNoHandshake(_ seq: Int64) async {
        // `initialize`, `account/read` or the thread's load answered with an error.
        let id = try? JSONDecoder().decode(JSONValue.self, from: R.replay(Self.midTurn).records[Int(seq) - 1].line)["id"]
        let refused = Self.journal(replacing: seq, with: ["id": id ?? .null, "error": ["code": -32_000, "message": "no"]])
        let (session, _) = R.make(replay: refused)
        await #expect(throws: Self.noHandshake) { try await session.start() }
        // The same step with no answer at all in the journal.
        let missing = TransportReplay(records: refused.records.filter { $0.seq != seq }, gaps: [seq...seq], exit: nil)
        let (other, _) = R.make(replay: missing)
        await #expect(throws: Self.noHandshake) { try await other.start() }
    }

    @Test func aThreadReplyBeforeTheAccountWasCheckedIsNotAHandshake() async {
        // The thread's reply is there, the account's is not: nothing says who pays.
        let records = R.replay(Self.midTurn).records.filter { $0.seq != 5 }
        let (session, _) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil))
        await #expect(throws: Self.noHandshake) { try await session.start() }
        #expect(!(await R.allEvents(session)).contains { if case .ready = $0 { true } else { false } })
    }

    @Test func onlyTheFirstAnswersOfAHandshakeCount() async throws {
        // A second `initialize` with another version, a second account with an API key and a
        // second `config/read` are not the handshake's: the session was running by then.
        let later: [(JournalRecord.Direction, JSONValue)] = [
            (.hostToAgent, ["id": 20, "method": "initialize"]), (.agentToHost, ["id": 20, "result": ["userAgent": "octopod/0.180.0"]]),
            (.hostToAgent, ["id": 21, "method": "account/read"]), (.agentToHost, ["id": 21, "result": ["account": ["type": "apiKey"]]]),
            (.hostToAgent, ["id": 22, "method": "thread/start"]), (.agentToHost, ["id": 22, "result": ["thread": ["id": "00000000-0000-4000-8000-0000000000ee"]]]),
            (.hostToAgent, ["id": 23, "method": "model/list"]), (.agentToHost, ["id": 23, "result": ["data": []]]),
        ]
        let events = try await R.events(replay: R.replay(Self.midTurn, then: later))
        #expect(events == (try await R.events(replay: Self.midTurn)))
    }

    @Test func aSecondConfigReadBeforeTheThreadDoesNotOverrideTheFirst() async {
        // Record 6 and 7 are the `config/read` and its answer: here the first answer says
        // "untrusted" and a second, squeezed in before the thread's load, says "trusted".
        let whole = R.replay(Self.midTurn).records
        var records = Array(whole.prefix(6)) + [R.record(7, .agentToHost, ["id": 3, "result": H.trustRead([H.cwd: "untrusted"])])]
        records.append(JournalRecord(seq: 8, direction: .hostToAgent, at: R.time(8), id: nil, line: Data(#"{"id":30,"method":"config/read"}"#.utf8)))
        records.append(R.record(9, .agentToHost, ["id": 30, "result": H.trustRead([H.cwd: "trusted"])]))
        records += whole.dropFirst(7).map { JournalRecord(seq: $0.seq + 2, direction: $0.direction, at: $0.at, id: $0.id, line: $0.line) }
        let (session, _) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil))
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { try await session.start() }
    }

    // MARK: Modes and sandboxes

    @Test func bypassInAFolderThatIsNotTrustedIsRefusedOnRestore() async {
        let (session, transport) = R.make(replay: "codex/journal-idle", folderTrusted: false, mode: .bypass)
        await #expect(throws: AgentFailure.refused(CodexSession.untrustedFolder)) { try await session.start() }
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
    }

    @Test func acceptEditsInAFolderThatIsNotTrustedRunsAsRules() async throws {
        let events = try await R.events(replay: R.replay("codex/journal-idle"), folderTrusted: false, mode: .acceptEdits)
        let ready = events.compactMap { if case .ready(let ready) = $0 { ready } else { nil } }
        #expect(ready.map(\.mode) == [.rules])
        #expect(ready.first?.conversationId == H.thread && ready.first?.subscription == "chatgpt")
    }

    @Test(arguments: [PermissionMode.plan, .bypass, .acceptEdits])
    func aTrustedThreadLoadedInAnotherModeIsRestored(_ mode: PermissionMode) async throws {
        // The journal's thread was loaded writable, in `rules`. Plan asks for read-only now.
        let (session, transport) = R.make(replay: "codex/journal-answered-approval", mode: mode)
        try await session.start()
        _ = try await session.send(codexInput("go"))
        let turn = try #require(transport.written.last)
        #expect(turn["params"]?["sandboxPolicy"]?["type"] == (mode == .plan ? "readOnly" : "workspaceWrite"))
        #expect(turn["params"]?["approvalPolicy"] == (mode == .bypass ? "never" : "on-request"))
    }

    @Test func aThreadLoadedReadOnlyInATrustedFolderIsRestored() async throws {
        // Loaded in plan mode, restored in `rules`: the turn carries its own sandbox.
        let whole = R.replay(Self.midTurn).records
        let opened = try JSONDecoder().decode(JSONValue.self, from: whole[8].line)
        guard case .object(var members) = opened, case .object(var result)? = members["result"] else {
            Issue.record("record 9 is not the thread's reply")
            return
        }
        result["sandbox"] = ["type": "readOnly", "networkAccess": false]
        members["result"] = .object(result)
        let (session, _) = R.make(replay: Self.journal(replacing: 9, with: .object(members)))
        try await session.start()
        // A sandbox no load of Octopod's asks for is refused, trusted or not.
        result["sandbox"] = ["type": "dangerFullAccess"]
        members["result"] = .object(result)
        let (wide, _) = R.make(replay: Self.journal(replacing: 9, with: .object(members)))
        await #expect(throws: AgentFailure.refused("sandbox not launched")) { try await wide.start() }
        // A reply that names no sandbox at all is not accepted either.
        result["sandbox"] = nil
        members["result"] = .object(result)
        let (none, _) = R.make(replay: Self.journal(replacing: 9, with: .object(members)))
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { try await none.start() }
        result["thread"] = ["id": "not-a-uuid"]
        members["result"] = .object(result)
        let (unreadable, _) = R.make(replay: Self.journal(replacing: 9, with: .object(members)))
        await #expect(throws: AgentFailure.handshakeFailed("unreadable thread")) { try await unreadable.start() }
    }

    // MARK: The catalog

    @Test func theCatalogIsSaidWithWhatWasReadWhenTheLastReadHasNoAnswer() async throws {
        // Records 17 and 18 are `skills/list` and its answer. Without the answer the catalog
        // is said before the first request of the started session, here the `turn/start`.
        let whole = R.replay(Self.midTurn)
        let cut = TransportReplay(records: whole.records.filter { $0.seq != 18 }, gaps: [], drops: [JournalDrop(seq: 18, bytes: 9_000_000)], exit: nil)
        let events = try await R.events(replay: cut)
        let catalogs = events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
        #expect(catalogs.count == 1)
        #expect(catalogs.first?.models.map(\.id) == ["gpt-6.2-astra", "gpt-6.2-sol"] && catalogs.first?.commands.isEmpty == true)
        let said = try #require(events.firstIndex { if case .catalog = $0 { true } else { false } })
        let turn = try #require(events.firstIndex(of: .turnStarted(id: "turn-1")))
        #expect(said < turn)
        // The limits are read at the catalog's record: the `turn/start`, record 19.
        let limits = events.compactMap { if case .limits(let limits) = $0 { limits } else { nil } }
        #expect(limits.first?.observedAt == R.time(19))
    }

    @Test func theCatalogIsSaidAtTheEndWhenTheJournalEndsInTheHandshake() async throws {
        // The journal ends after the thread's reply and `thread/started`: no read was answered.
        let log = CodexLog()
        // Record 11 is the first read, written and not answered.
        let (session, transport) = R.make(replay: TransportReplay(records: R.head(Self.midTurn, 11), gaps: [], exit: nil), log: log)
        transport.live.onWrite { line in
            // The three reads nobody wrote are sent now; `model/list` is answered in full.
            guard line["method"] == "model/list", let id = line["id"] else { return nil }
            transport.live.feed(["id": id, "result": ["data": [["id": "gpt-6.2-astra", "displayName": "Astra"]]]])
            return nil
        }
        let read = CodexEvents(session.events)
        let starting = Task { try await session.start() }
        // The start waits for the read the earlier host wrote: no catalog yet.
        #expect(await codexEventually { await session.pendingReads != nil })
        #expect(!read.all.contains { if case .catalog = $0 { true } else { false } })
        transport.live.feed(["id": 5, "result": ["rateLimits": ["primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1_800_003_600]]]])
        try await starting.value
        #expect(transport.written.map { $0["method"] } == ["model/list", "collaborationMode/list", "skills/list"])
        _ = await session.stop()
        await read.waitForEnd()
        let events = read.all
        // The journaled read's answer was expected. (The one counted is the hand transport's
        // own second answer to `model/list`.)
        #expect(log.lines.last?.contains("unexpected-response=1") == true)
        let catalogs = events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
        #expect(catalogs.map(\.models.count) == [1] && catalogs.first?.modes == [.rules, .acceptEdits, .bypass])
        // The limits are the journaled read's answer, read at the host's time.
        let limits = events.compactMap { if case .limits(let limits) = $0 { limits } else { nil } }
        #expect(limits.first?.observedAt == R.hostTime)
    }

    @Test func aReadThatNeverAnswersDoesNotHoldTheCatalogForever() async throws {
        let clock = CodexSetClock(R.hostTime)
        let transport = CodexReplayedTransport(TransportReplay(records: R.head(Self.midTurn, 11), gaps: [], exit: nil))
        let session = CodexSession(
            spec: H.spec(), transport: transport, clock: { clock.read() }, requestTimeout: .seconds(30), stopWait: .milliseconds(20), log: { _ in })
        let starting = Task { try await session.start() }
        #expect(await codexEventually { await session.pendingReads != nil })
        // The earlier host's read gets the request timeout from the restore on.
        clock.set(R.hostTime.addingTimeInterval(31))
        try await starting.value
        #expect(await session.journaled.isEmpty)
        _ = await session.stop()
        let catalogs = await R.allEvents(session).filter { if case .catalog = $0 { true } else { false } }
        #expect(catalogs.count == 1)
    }

    @Test func theFirstGapEndsTheHandshake() async throws {
        // The journal was cut inside what would be the reads: the handshake is over there.
        let replay = Self.cut(after: 11, [Self.message("msg-9", "tail", turn: "turn-7"), Self.turnEnd("turn-7")])
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        #expect(transport.written.isEmpty)
        #expect(await session.pendingReads == nil)
        _ = await session.stop()
        let events = await R.allEvents(session)
        let said = try #require(events.firstIndex { if case .catalog = $0 { true } else { false } })
        let turn = try #require(events.firstIndex(of: .turnStarted(id: "turn-7")))
        #expect(said < turn)
        #expect(await session.pinSeq == 11)
    }

    @Test func aRefusedReadLeavesItsPartOfTheCatalogEmpty() async throws {
        // `model/list` (record 14) and `skills/list` (record 18) answered with errors.
        var replay = Self.journal(replacing: 14, with: ["id": 6, "error": ["code": -32_000, "message": "no"]])
        replay = TransportReplay(
            records: replay.records.map { $0.seq == 18 ? R.record(18, .agentToHost, ["id": 8, "error": ["code": -32_000, "message": "no"]]) : $0 },
            gaps: [], exit: nil)
        let events = try await R.events(replay: replay)
        let catalogs = events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
        #expect(catalogs.count == 1 && catalogs.first?.models.isEmpty == true && catalogs.first?.commands.isEmpty == true)
        #expect(catalogs.first?.modes.contains(.plan) == true)
        // The limits are those of record 12, said at the last read's record.
        let limits = events.compactMap { if case .limits(let limits) = $0 { limits } else { nil } }
        #expect(limits.first?.observedAt == R.time(18))
    }

    // MARK: Turns across a gap

    @Test func theTailOfATurnAfterACheckpointIsShownAsItsTurn() async throws {
        // The handshake is pinned, the journal was cut, and what is kept begins inside turn-7.
        let replay = Self.cut([Self.message("msg-9", "tail", turn: "turn-7"), Self.turnEnd("turn-7")])
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        // The session is idle: the next message starts a turn.
        #expect(try await session.send(codexInput("next")) == .startedTurn)
        #expect(transport.written.first?["method"] == "turn/start" && transport.written.first?["id"] == 103)
        let events = try await R.events(replay: replay)
        #expect(Self.turns(events) == [.turnStarted(id: "turn-7"), .turnEnded(TurnEnd(outcome: .completed, startedByAgent: true))])
        #expect(events.compactMap(\.codexItem).map(\.kind) == [.assistantText(text: "tail")])
    }

    @Test func aJournalCutInsideARunningTurnRestoresThatTurn() async throws {
        let command = Self.note("item/started", ["item": CodexMapping.command("exec-4"), "threadId": .string(H.thread), "turnId": "turn-7"])
        let (session, transport) = R.make(replay: Self.cut([command]))
        try await session.start()
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.first?["params"]?["expectedTurnId"] == "turn-7")
    }

    @Test func aRequestAfterAGapBringsItsTurn() async throws {
        let ask: JSONValue = ["id": 4, "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(H.thread), "turnId": "turn-7", "itemId": "exec-4", "kind": "command", "command": "ls", "cwd": .string(H.cwd),
            "availableDecisions": ["accept", "decline"],
        ]]
        let (session, transport) = R.make(replay: Self.cut([ask]))
        try await session.start()
        try await session.answer(AgentRequestID(raw: "4"), with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written == [["id": 4, "result": ["decision": "accept"]]])
        #expect(await session.currentTurnId == "turn-7")
    }

    @Test func aTurnThatEndedInAGapIsClosedAndItsRequestWithdrawn() async throws {
        // turn-1 runs with an approval open when the gap begins; after it, turn-2 is running.
        let kept = R.replay("codex/journal-open-approval").records
        let replay = TransportReplay(
            records: kept + [R.record(60, .agentToHost, Self.message("msg-5", "later", turn: "turn-2"))], gaps: [24...59], exit: nil)
        let (session, transport) = R.make(replay: replay)
        try await session.start()
        await #expect(throws: AgentFailure.refused("unknown request")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.map { $0["params"]?["expectedTurnId"] } == ["turn-2"])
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
        let replay = TransportReplay(records: kept + [R.record(60, .agentToHost, Self.turnEnd("turn-4"))], gaps: [26...59], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(Self.turns(events) == [.turnStarted(id: "turn-1"), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        // With no turn running, the end of a turn nobody saw begin changes nothing.
        let idle = try await R.events(replay: Self.cut([Self.turnEnd("turn-4")]))
        #expect(Self.turns(idle).isEmpty)
    }

    @Test func aTurnThatStartsAfterAGapNeedsNoHelp() async throws {
        let kept = R.replay(Self.midTurn).records
        let replay = TransportReplay(
            records: kept + [R.record(60, .agentToHost, Self.turnStart("turn-2")), R.record(61, .agentToHost, Self.message("m", "x", turn: "turn-2"))],
            gaps: [26...59], exit: nil)
        let events = try await R.events(replay: replay)
        // The mapper ends the turn before a `turn/started` by itself; nothing is closed twice.
        #expect(Self.turns(events).prefix(3) == [
            .turnStarted(id: "turn-1"), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .turnStarted(id: "turn-2"),
        ])
        #expect(Self.turns(events).count == 4)
    }

    @Test func onlyALineOfThisThreadAboutAnItemOrATurnSettlesTheTurn() async throws {
        let other = "00000000-0000-4000-8000-0000000000ff"
        let tail: [JSONValue] = [
            // Another thread's item, a line that names no turn, a turn id that is not one,
            // usage that names a turn, a line that is not JSON-RPC: none settles anything.
            Self.message("sub-1", "sub", turn: "turn-9", thread: other),
            Self.note("item/completed", ["item": ["type": "agentMessage", "id": "m0", "text": "a"], "threadId": .string(H.thread)]),
            Self.note("item/completed", ["item": ["type": "agentMessage", "id": "m1", "text": "b"], "threadId": .string(H.thread), "turnId": "né"]),
            Self.note("thread/tokenUsage/updated", ["threadId": .string(H.thread), "turnId": "turn-9", "tokenUsage": [:]]),
            Self.note("item/completed", ["item": ["type": "agentMessage", "id": "m2", "text": "c"], "turnId": "turn-9"]),
            ["id": 1, "result": [:]],
            // This one does: the turn of the session's own thread.
            Self.message("msg-9", "tail", turn: "turn-7"),
            // The gap is settled: a later line of another turn changes nothing.
            Self.message("msg-10", "late", turn: "turn-8"),
        ]
        let (session, _) = R.make(replay: Self.cut(tail))
        try await session.start()
        #expect(await session.currentTurnId == "turn-7")
    }

    @Test func aGapInsideOneTurnChangesNothingOfIt() async throws {
        // Deltas dropped from the ring: the turn before and after the gap is the same one.
        let kept = R.replay(Self.midTurn).records
        let replay = TransportReplay(
            records: kept + [R.record(40, .agentToHost, Self.message("msg-1", "done", turn: "turn-1"))], gaps: [26...39], exit: nil)
        let events = try await R.events(replay: replay)
        #expect(Self.turns(events).first == .turnStarted(id: "turn-1") && Self.turns(events).count == 2)
        #expect(events.count { $0 == .turnStarted(id: "turn-1") } == 1)
    }

    // MARK: The transport's side

    @Test func aTransportWithNothingToReplayShakesHandsAsBefore() async throws {
        let (session, transport) = R.make(replay: nil)
        try await session.start()
        #expect(transport.replayCalls == 1)
        #expect(transport.written.first?["method"] == "initialize" && transport.written.contains { $0["method"] == "thread/start" })
    }

    @Test func aReplayThatNeverComesFailsTheStartAndStopsTheTransport() async {
        let (session, transport) = R.make(replay: R.replay(Self.midTurn), held: true, timeout: .milliseconds(50))
        await #expect(throws: AgentFailure.timedOut("replay")) { try await session.start() }
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
    }

    @Test func aStopWhileTheReplayIsAwaitedStands() async {
        let (session, transport) = R.make(replay: R.replay(Self.midTurn), held: true)
        let starting = Task { try await session.start() }
        #expect(await codexEventually { transport.replayCalls == 1 })
        _ = await session.stop()
        await #expect(throws: AgentFailure.handshakeFailed("process ended")) { try await starting.value }
        #expect(transport.written.isEmpty)
        // The hand transport's exit says two lines were lost.
        #expect(await R.allEvents(session) == [Self.incomplete, .exited(CodexHandTransport.stoppedExit)])
    }

    // MARK: The log and the ids

    @Test func theLogOfARestoreHoldsCountsOnly() async throws {
        let log = CodexLog()
        let (session, transport) = R.make(replay: R.replay("codex/journal-exited", then: [], gaps: [30...31], drops: [JournalDrop(seq: 32, bytes: 5)]), log: log)
        transport.live.silence()
        try await session.start()
        #expect(log.lines.contains("codex session s1: restored: records=23 gaps=1 drops=1 lost=0"))
        #expect(log.lines.contains("codex session s1: ready: trusted folder"))
        let text = log.lines.joined(separator: "\n")
        for secret in ["panicked", "touch", "sleep 60", "prolite", "gpt-6.2", H.cwd] {
            #expect(!text.contains(secret), "\(secret)")
        }
    }

    @Test func onlyAnAnswerNamesTheRequestItAnswers() {
        #expect(JSONRPCMessage.result(id: .number(4), [:]).answeredId == .number(4))
        #expect(JSONRPCMessage.error(id: .string("a"), code: 1, message: "").answeredId == .string("a"))
        #expect(JSONRPCMessage.error(id: nil, code: 1, message: "").answeredId == nil)
        #expect(JSONRPCMessage.request(id: .number(4), method: "m", params: .null).answeredId == nil)
        #expect(JSONRPCMessage.initialized.answeredId == nil)
    }

    @Test func reservedRequestIdsAreNeverGivenOutAgain() {
        var correlator = RPCCorrelator()
        #expect(correlator.next() == 1)
        correlator.reserve(through: 40)
        #expect(correlator.next() == 41)
        // Only forward, and never past the end of a journal's numbers.
        correlator.reserve(through: 7)
        correlator.reserve(through: -3)
        #expect(correlator.next() == 42)
        correlator.reserve(through: .max)
        #expect(correlator.next() == RPCCorrelator.maxReserved + 1)
    }
}
