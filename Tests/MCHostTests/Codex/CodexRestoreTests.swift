import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: a Codex session whose app-server outlived the app is restored from the journal.
/// Nothing is written to the process, the state is the one a host that never left would
/// have, an open request is shown again and never answered by the restore, and the folder's
/// trust is the one the journal and the launch spec both vouch for.
@Suite(.timeLimit(.minutes(2)))
struct CodexRestoreTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private let allow = ApprovalAnswer.allow(scope: .once, switchMode: nil)

    private static func isCatalog(_ event: AgentEvent) -> Bool {
        if case .catalog = event { true } else { false }
    }

    // MARK: Nothing is written, and the state is the live one

    @Test func restoringWritesNothingToTheAgent() async throws {
        let (session, transport) = R.make(replay: "codex/journal-mid-turn")
        try await session.start()
        // No second initialize, thread/start or turn/start: nothing at all.
        #expect(transport.written.isEmpty)
        #expect(transport.replayCalls == 1)
    }

    /// What the engine's replay gate and history cut read of a restored session
    /// (`EventCounting`, `HandshakePinning`).
    @Test func aRestoreCountsWhatItToldAndSaysWhereItsHandshakeEnds() async throws {
        let (session, _) = R.make(replay: "codex/journal-mid-turn")
        try await session.start()
        let seqs = R.replay("codex/journal-mid-turn").records.map(\.seq)
        let end = await session.handshakeEnd
        #expect(seqs.contains(end))
        #expect(end < (seqs.max() ?? 0), "the conversation follows the handshake")
        let told = await session.emittedEvents
        #expect(told >= 8)
        // Nothing more was told: the count is what the replay queued.
        #expect(await session.emittedEvents == told)
    }

    @Test func theListsThatChangedAreReadAgainAfterARestore() async throws {
        // A command ran in the journal's turn: it may have left a background terminal behind.
        let (session, transport) = R.make(replay: "codex/journal-answered-approval")
        transport.live.silence()
        try await session.start()
        #expect(await codexEventually { !transport.allWritten.isEmpty })
        _ = await session.stop()
        // Nothing but reads of lists, and the interrupt-free stop: no handshake, no turn.
        let methods = Set(transport.allWritten.compactMap { $0["method"]?.stringValue })
        #expect(methods.isSubset(of: R.rereads) && methods.contains("thread/backgroundTerminals/list"))
    }

    @Test(arguments: CodexRestore.fixtures)
    func theRestoredStateIsTheLiveOne(_ fixture: String) async throws {
        // The same lines fed live and fed as a replay produce the same events (ids, order,
        // text). The live session read each line at its record's time; the restored one has
        // a clock that shows another day, so its times can only be the records' own.
        let restored = try await R.events(replay: fixture)
        let live = try await R.events(live: fixture)
        // The policy is told when it changes live, and once at the end of a fold: the same
        // policy, at another place. Everything else is the same, in the same order.
        func isPolicy(_ event: AgentEvent) -> Bool {
            if case .policy = event { true } else { false }
        }
        #expect(restored.filter { !isPolicy($0) } == live.filter { !isPolicy($0) })
        #expect(restored.filter(isPolicy) == live.filter(isPolicy) && restored.filter(isPolicy).count == 1)
        #expect(restored.count >= 8)
        let times = restored.compactMap(\.codexItem).map(\.at)
        #expect(!times.isEmpty && times.allSatisfy { $0 < R.hostTime })
    }

    @Test func aMessageIsShownAtItsRecordsTime() async throws {
        let rows = try await R.events(replay: "codex/journal-idle").compactMap(\.codexItem)
        // Record 23 is the echo of the user's message, record 27 the complete reply.
        #expect(rows.map(\.at) == [R.time(23), R.time(27)])
        #expect(rows.map(\.kind) == [.userMessage(text: "go"), .assistantText(text: "done")])
    }

    @Test func aMessageAfterAMidTurnRestoreSteersTheJournaledTurn() async throws {
        let (session, transport) = R.make(replay: "codex/journal-mid-turn")
        try await session.start()
        // The thread and the running turn come from the journal.
        #expect(try await session.send(codexInput("and then?")) == .injected)
        #expect(transport.written.count == 1)
        let steer = try #require(transport.written.first)
        #expect(steer["method"] == "turn/steer")
        #expect(steer["params"]?["threadId"] == .string(H.thread))
        #expect(steer["params"]?["expectedTurnId"] == "turn-1")
    }

    // MARK: Approvals

    @Test func anOpenApprovalIsStillAnswerableOnce() async throws {
        let (session, transport) = R.make(replay: "codex/journal-open-approval")
        try await session.start()
        try await session.answer(R.approval, with: allow)
        #expect(transport.written == [["id": 0, "result": ["decision": "accept"]]])
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        #expect(transport.written.count == 1)
        #expect(await session.openRequests.isEmpty)
        #expect(await session.answeredRequests == [R.approval])
    }

    @Test func anOpenApprovalIsShownOnceAndNeverAnsweredByTheRestore() async throws {
        let (session, transport) = R.make(replay: "codex/journal-open-approval")
        transport.live.silence()
        try await session.start()
        #expect(transport.written.isEmpty)
        #expect(await session.openRequests == [R.approval])
        #expect(await session.answeredRequests.isEmpty)
        _ = await session.stop()
        let shown = await R.allEvents(session).compactMap(\.codexApproval)
        #expect(shown.map(\.id) == [R.approval])
        // The card is the one the first host showed, so the stored decision still matches it.
        let request = try #require(shown.first)
        #expect(request.readable && request.offersSessionScope && !request.alwaysEscalate)
        #expect(request.kind == .tool(name: "shell", input: ["command": "touch b.txt", "cwd": .string(H.cwd)]), "\(request.kind)")
        #expect(request.toolUseId == "exec-1" && request.cwd == H.cwd)
        // Stopping wrote an interrupt and no answer.
        #expect(transport.written.map { $0["method"] } == ["turn/interrupt"])
    }

    @Test func anApprovalAnsweredBeforeTheRestartIsClosed() async throws {
        let (session, transport) = R.make(replay: "codex/journal-answered-approval")
        try await session.start()
        // The journal holds its answer: an engine resolves its own record with that.
        #expect(await session.openRequests.isEmpty)
        #expect(await session.answeredRequests == [R.approval])
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        // An id that was never asked under is not "answered".
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: "41"), with: .deny(message: nil))
        }
        #expect(transport.written.isEmpty)
    }

    // MARK: Request ids

    @Test func newRequestIdsContinueAboveTheJournaledOnes() async throws {
        let (session, transport) = R.make(replay: "codex/journal-mid-turn")
        try await session.start()
        _ = try await session.send(codexInput("more"))
        let journaled = R.replay("codex/journal-mid-turn").records.filter { $0.direction == .hostToAgent }
            .compactMap { JSONRPCMessage.decode($0.line) }
            .compactMap { message -> Int64? in if case .request(.number(let id), _, _) = message { id } else { nil } }
        #expect(journaled.max() == 9)
        // Above every id an earlier host used, and above the journal's 25 numbers.
        #expect(transport.written.first?["id"] == 26)
    }

    @Test func aRequestIdOlderThanTheJournalKeepsIsNotReusedEither() async throws {
        // The head is all that is kept: whatever was sent in the gap had an id of at most 40.
        let (session, transport) = R.make(replay: TransportReplay(records: R.head("codex/journal-mid-turn", 18), gaps: [19...40], exit: nil))
        try await session.start()
        _ = try await session.send(codexInput("more"))
        #expect(transport.written.first?["id"] == 41)
    }

    // MARK: Gaps

    @Test func aGapOverDeltasStillYieldsTheCompletedItem() async throws {
        let whole = R.replay("codex/journal-idle")
        let cut = TransportReplay(records: whole.records.filter { ![25, 26].contains($0.seq) }, gaps: [25...26], exit: nil)
        let events = try await R.events(replay: cut, folderTrusted: false)
        #expect(events.compactMap(\.codexItem).map(\.kind) == [.userMessage(text: "go"), .assistantText(text: "done")])
        #expect(!events.contains { if case .textDelta = $0 { true } else { false } })
        // Nothing else differs from the whole journal.
        let all = try await R.events(replay: "codex/journal-idle")
        #expect(events == all.filter { if case .textDelta = $0 { false } else { true } })
    }

    // MARK: The end

    @Test func aReplayThatEndsInAnExitIsADeadSession() async throws {
        let (session, transport) = R.make(replay: "codex/journal-exited")
        try await session.start()
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("more")) }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(R.approval, with: .deny(message: nil)) }
        let events = await R.allEvents(session)
        // The open request is withdrawn, the turn is closed, and `exited` is the last event.
        #expect(events.suffix(3) == [
            .approvalCancelled(R.approval), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)),
            .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "thread panicked")),
        ])
        #expect(events.contains { $0.codexToolCall?.status == .failed })
        #expect(transport.written.isEmpty)
    }

    @Test func aReplayWithoutTheThreadsResultIsRefused() async {
        let refusal = AgentFailure.handshakeFailed("journal has no handshake")
        let (empty, transport) = R.make(replay: TransportReplay(records: [], gaps: [1...9], exit: nil))
        await #expect(throws: refusal) { try await empty.start() }
        // The session is stopped, and nothing was written.
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
        #expect(await R.allEvents(empty).last == .exited(CodexHandTransport.stoppedExit))
        // Record 8 is the `thread/start`; its answer is record 9.
        let (asked, _) = R.make(replay: TransportReplay(records: R.head("codex/journal-mid-turn", 8), gaps: [], exit: nil))
        await #expect(throws: refusal) { try await asked.start() }
    }

    // MARK: Trust

    @Test func theUntrustedPolicySurvivesARestore() async throws {
        let (session, transport) = R.make(replay: "codex/journal-idle", folderTrusted: false)
        try await session.start()
        _ = try await session.send(codexInput("edit"))
        #expect(transport.written.last?["method"] == "turn/start")
        #expect(transport.written.last?["params"]?["sandboxPolicy"]?["type"] == "readOnly")
        #expect(transport.written.last?["params"]?["approvalPolicy"] == "on-request")
        await #expect(throws: AgentFailure.refused(CodexSession.untrustedFolder)) { try await session.apply(.mode(.bypass)) }
    }

    @Test func aTrustedFolderIsRestoredWritable() async throws {
        // The journaled `config/read` reply names the folder as trusted in the user's layer.
        let (session, transport) = R.make(replay: "codex/journal-answered-approval", folderTrusted: true)
        try await session.start()
        _ = try await session.send(codexInput("edit"))
        #expect(transport.written.last?["method"] == "turn/start")
        #expect(transport.written.last?["params"]?["sandboxPolicy"]?["type"] == "workspaceWrite")
        try await session.apply(.mode(.acceptEdits))
        _ = await session.stop()
        let events = await R.allEvents(session)
        #expect(!events.contains(.notice(.warning(CodexSession.untrustedFolderWarning))))
        let catalog = events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
        #expect(catalog.map(\.modes) == [[.rules, .acceptEdits, .plan, .bypass]])
    }

    @Test func aTrustedSpecWithoutAJournaledConfigReadStaysReadOnly() async throws {
        // The first host was told "untrusted" and never asked Codex: nothing vouches for the folder.
        let (session, transport) = R.make(replay: "codex/journal-idle", folderTrusted: true)
        try await session.start()
        _ = try await session.send(codexInput("edit"))
        #expect(transport.written.last?["params"]?["sandboxPolicy"]?["type"] == "readOnly")
        _ = await session.stop()
        #expect(await R.allEvents(session).contains(.notice(.warning(CodexSession.untrustedFolderWarning))))
    }

    @Test func theSpecCanOnlyNarrowTheJournaledTrust() async throws {
        // Codex trusts the folder and loaded the thread writable; the launch spec no longer does.
        let (session, transport) = R.make(replay: "codex/journal-mid-turn", folderTrusted: false)
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { try await session.start() }
        #expect(transport.stopCalls == 1 && transport.written.isEmpty)
        #expect(!(await R.allEvents(session)).contains { if case .ready = $0 { true } else { false } })
    }

    @Test(arguments: ["project", "sessionFlags"])
    func trustFromAnotherLayerThanTheUsersIsNotRestored(_ layer: String) async throws {
        // Record 7 is the `config/read` reply. Here another layer than the user's says "trusted".
        var records = R.replay("codex/journal-mid-turn").records
        records[6] = R.record(7, .agentToHost, ["id": 3, "result": H.trustRead([H.cwd: "trusted"], layer: layer)])
        let (session, _) = R.make(replay: TransportReplay(records: records, gaps: [], exit: nil))
        // The folder is not trusted, so the writable thread of the journal is not accepted.
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { try await session.start() }
    }

    @Test func aConfigReadAnsweredAfterTheThreadLoadedGrantsNothing() async throws {
        // The untrusted journal, then a `config/read` an earlier host sent later, answered "trusted".
        let replay = R.replay("codex/journal-idle", then: [
            (.hostToAgent, ["id": 9, "method": "config/read", "params": ["cwd": .string(H.cwd), "includeLayers": true]]),
            (.agentToHost, ["id": 9, "result": H.trustRead([H.cwd: "trusted"])]),
        ])
        let (session, transport) = R.make(replay: replay, folderTrusted: true)
        try await session.start()
        _ = try await session.send(codexInput("edit"))
        #expect(transport.written.last?["params"]?["sandboxPolicy"]?["type"] == "readOnly")
    }

    // MARK: The broker's side

    @Test func turnEndsWithNothingOpenAreCheckpoints() {
        let completed = AgentEvent.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))
        #expect(CodexLaunch.isCheckpoint(completed, openApprovals: 0))
        #expect(!CodexLaunch.isCheckpoint(completed, openApprovals: 1))
        #expect(!CodexLaunch.isCheckpoint(completed, openApprovals: -1))
        #expect(CodexLaunch.isCheckpoint(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: true)), openApprovals: 0))
        #expect(!CodexLaunch.isCheckpoint(.turnStarted(id: "turn-1"), openApprovals: 0))
        #expect(!CodexLaunch.isCheckpoint(.notice(.compacting), openApprovals: 0))
    }

    @Test func onlyStreamedPiecesAreEphemeral() throws {
        func isEphemeral(_ line: Data) -> Bool {
            CodexLaunch.ephemeralPrefixes.contains { line.starts(with: $0) }
        }
        let methods = R.fixtures.flatMap { R.replay($0).records }.filter { $0.direction == .agentToHost }
        // In the journals only the two message deltas of a turn are streamed pieces.
        #expect(methods.filter { isEphemeral($0.line) }.count == 4)
        #expect(methods.filter { isEphemeral($0.line) }.allSatisfy { JSONRPCMessage.decode($0.line) == JSONRPCMessage.decode($0.line).flatMap { message in
            if case .notification("item/agentMessage/delta", _) = message { message } else { nil }
        } })
        for method in ["item/agentMessage/delta", "item/commandExecution/outputDelta", "item/plan/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta"] {
            #expect(isEphemeral(Data(#"{"method":"\#(method)","params":{}}"#.utf8)), "\(method)")
        }
        // A complete item, a request, an answer and a turn's end are never dropped first.
        for method in ["item/completed", "item/started", "turn/completed", "item/agentMessage/deltaX", "item/commandExecution/requestApproval"] {
            #expect(!isEphemeral(Data(#"{"method":"\#(method)","params":{}}"#.utf8)), "\(method)")
        }
        #expect(!isEphemeral(Data(#"{"id":1,"result":{"method":"item/agentMessage/delta"}}"#.utf8)))
        #expect(CodexLaunch.ephemeralPrefixes.allSatisfy { (1...256).contains($0.count) } && CodexLaunch.ephemeralPrefixes.count <= 16)
    }

    @Test func theCatalogEndsTheHandshake() async throws {
        // What the broker must pin: everything up to the catalog, which is the last event of a start.
        let events = try await R.events(replay: TransportReplay(records: R.head("codex/journal-mid-turn", 18), gaps: [], exit: nil))
        let end = try #require(events.firstIndex(where: CodexLaunch.endsHandshake))
        #expect(Self.isCatalog(events[end]))
        #expect(events.filter(CodexLaunch.endsHandshake).count == 1)
        #expect(!CodexLaunch.endsHandshake(.turnStarted(id: nil)))
    }
}
