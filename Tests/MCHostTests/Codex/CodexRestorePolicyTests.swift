import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: the policy Codex runs with and the thread's queue across a restore. The policy comes
/// from the journal's last accepted `turn/start` (never from the spec), the messages that
/// wait in the queue are known again, and a message that is queued or sent again is not
/// written twice.
@Suite(.timeLimit(.minutes(2)))
struct CodexRestorePolicyTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private typealias D = CodexDurable
    private typealias L = CodexLines
    private static let idle = "codex/journal-answered-approval"
    private static let midTurn = "codex/journal-mid-turn"
    private static let queuedMessage = UUID(uuidString: "00000000-0000-4000-8000-0000000000b7") ?? UUID()

    /// A `turn/start` as a session in `mode` writes it, for `message`.
    private static func start(_ id: Int, mode: PermissionMode, message: UUID = UUID()) -> JSONValue {
        let policy = CodexLaunch.policy(mode: mode, folderTrusted: true)
        return ["id": .number(Double(id)), "method": "turn/start", "params": [
            "threadId": .string(H.thread), "approvalPolicy": policy.approval.json, "sandboxPolicy": policy.sandbox.json,
            "collaborationMode": ["mode": .string(policy.collaboration.mode)], "clientUserMessageId": .string(message.uuidString.lowercased()),
        ]]
    }

    private static func accepted(_ id: Int, turn: String) -> JSONValue {
        ["id": .number(Double(id)), "result": ["turn": ["id": .string(turn)]]]
    }

    /// A `thread/queue/add` for `message`, and Codex's answer to it.
    private static func queueAdd(_ id: Int, _ message: UUID = queuedMessage) -> JSONValue {
        ["id": .number(Double(id)), "method": "thread/queue/add", "params": [
            "threadId": .string(H.thread), "clientUserMessageId": .string(message.uuidString.lowercased()),
        ]]
    }

    private static func queueAdded(_ id: Int, entry: String = "queued-1", _ message: UUID = queuedMessage) -> JSONValue {
        ["id": .number(Double(id)), "result": ["queuedSubmission": ["id": .string(entry), "clientUserMessageId": .string(message.uuidString.lowercased())]]]
    }

    /// What `events` say of the queued message.
    private static func states(_ events: [AgentEvent]) -> [AgentEvent] {
        events.filter { if case .inputState(queuedMessage, _) = $0 { true } else { false } }
    }

    /// The journal at rest, then a turn an earlier host started in `mode` that still runs.
    private static func running(in mode: PermissionMode, then more: [(JournalRecord.Direction, JSONValue)] = []) -> TransportReplay {
        R.replay(idle, then: [
            (.hostToAgent, start(30, mode: mode)), (.agentToHost, accepted(30, turn: "turn-2")), (.agentToHost, L.turnStart("turn-2")),
        ] + more)
    }

    // MARK: The policy that runs

    @Test func thePolicyComesFromTheJournalsLastAcceptedTurnStart() async throws {
        let rules = CodexLaunch.policy(mode: .rules, folderTrusted: true)
        let bypass = CodexLaunch.policy(mode: .bypass, folderTrusted: true)
        // The journal's own turn ran in `rules`; the spec says the same.
        let (same, _) = D.make(replay: Self.idle)
        try await same.start()
        #expect(await same.appliedPolicy == same.currentPolicy)
        #expect(await same.appliedPolicy == CodexSession.AppliedPolicy(approval: rules.approval, sandbox: rules.sandbox, collaboration: .standard))
        await same.detach()
        // A turn started in bypass, restored with a spec that says `rules`: what Codex runs
        // with is still bypass, not what the spec would send.
        let (session, _) = D.make(replay: Self.running(in: .bypass), mode: .rules)
        try await session.start()
        #expect(await session.appliedPolicy == CodexSession.AppliedPolicy(approval: bypass.approval, sandbox: bypass.sandbox, collaboration: .standard))
        #expect(await session.appliedPolicy != session.currentPolicy)
        await session.detach()
        // A `turn/start` that was refused changed nothing, and one whose policy cannot be read leaves it unknown.
        let refused: JSONValue = ["id": 30, "error": ["code": -32_000, "message": "busy"]]
        let (kept, _) = D.make(replay: R.replay(Self.idle, then: [(.hostToAgent, Self.start(30, mode: .bypass)), (.agentToHost, refused)]))
        try await kept.start()
        #expect(await kept.appliedPolicy == kept.currentPolicy)
        await kept.detach()
        let odd: JSONValue = ["id": 30, "method": "turn/start", "params": ["approvalPolicy": "untrusted", "sandboxPolicy": ["type": "dangerFullAccess"]]]
        let (unknown, _) = D.make(replay: R.replay(Self.idle, then: [(.hostToAgent, odd), (.agentToHost, Self.accepted(30, turn: "turn-2"))]))
        try await unknown.start()
        #expect(await unknown.appliedPolicy == nil)
        await unknown.detach()
    }

    @Test func thePoliciesOfJournaledLinesAreReadStrictly() {
        let plan = CodexLaunch.policy(mode: .plan, folderTrusted: true)
        let line = Self.start(1, mode: .plan)["params"] ?? .null
        #expect(CodexSession.turnPolicy(line) == CodexSession.AppliedPolicy(approval: plan.approval, sandbox: plan.sandbox, collaboration: .plan))
        // Any part that is not one Octopod sends makes the whole unknown.
        #expect(CodexSession.turnPolicy(["approvalPolicy": "on-request", "sandboxPolicy": ["type": "readOnly", "networkAccess": false]]) == nil)
        #expect(CodexSession.turnPolicy(["approvalPolicy": "on-request", "collaborationMode": ["mode": "default"]]) == nil)
        #expect(CodexSession.turnPolicy(["sandboxPolicy": ["type": "readOnly", "networkAccess": false], "collaborationMode": ["mode": "default"]]) == nil)
        #expect(CodexSession.loadPolicy(["approvalPolicy": "never", "sandbox": "read-only"])
            == CodexSession.AppliedPolicy(approval: .never, sandbox: .readOnly(network: false), collaboration: .standard))
        #expect(CodexSession.loadPolicy(["approvalPolicy": "on-request", "sandbox": "workspace-write"])?.sandbox == .workspaceWrite(network: false))
        #expect(CodexSession.loadPolicy(["approvalPolicy": "on-request", "sandbox": "danger-full-access"]) == nil)
        #expect(CodexSession.loadPolicy(["sandbox": "read-only"]) == nil)
    }

    @Test func aBypassTurnRestoredUnderRulesTakesNoQueuedMessage() async throws {
        // The turn runs in bypass. A message queued now would start its turn in bypass too.
        let (session, transport) = D.make(replay: Self.running(in: .bypass), mode: .rules)
        try await session.start()
        await #expect(throws: AgentFailure.refused(CodexSession.modeChangedMidTurn)) {
            _ = try await session.send(codexInput("later", queue: true))
        }
        #expect(transport.writes.isEmpty)
        // The turn itself is the user's: it is told (wider policy), and not interrupted.
        await session.detach()
        let events = await R.allEvents(session)
        #expect(D.warnings(events).contains(CodexSession.widerTurnWarning))
        #expect(!transport.written.contains { $0["method"] == "turn/interrupt" })
    }

    @Test func aTurnNobodyAskedForIsInterruptedUnderAPolicyTheSpecDoesNotHold() async throws {
        // The bypass turn ended in the journal, and then the agent began a turn by itself:
        // it runs in bypass, and the spec says `rules`.
        let replay = Self.running(in: .bypass, then: [(.agentToHost, L.turnEnd("turn-2")), (.agentToHost, L.turnStart("turn-3"))])
        let (session, transport) = D.make(replay: replay, mode: .rules)
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await codexEventually { transport.writes.contains { $0.line["method"] == "turn/interrupt" } })
        let interrupt = try #require(transport.writes.first { $0.line["method"] == "turn/interrupt" })
        #expect(interrupt.line["params"] == ["threadId": .string(H.thread), "turnId": "turn-3"])
        #expect(await events.wait { $0.contains(.notice(.warning(CodexSession.startedUnderOldMode))) })
        // Once, also for a turn that begins live.
        transport.live.feed(L.turnEnd("turn-3"))
        transport.live.feed(L.turnStart("turn-4"))
        #expect(await codexEventually { transport.writes.count { $0.line["method"] == "turn/interrupt" } == 2 })
        await session.detach()
        // With the spec in bypass too, nothing is interrupted.
        let (same, untouched) = D.make(replay: replay, mode: .bypass)
        try await same.start()
        try await Task.sleep(for: .milliseconds(30))
        #expect(!untouched.writes.contains { $0.line["method"] == "turn/interrupt" })
        await same.detach()
    }

    @Test func aPlanModeSpecOverATurnInRulesQueuesNothing() async throws {
        // The journal's turn runs in `rules`; the spec says plan now.
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), mode: .plan)
        try await session.start()
        await #expect(throws: AgentFailure.refused(CodexSession.modeChangedMidTurn)) {
            _ = try await session.send(codexInput("later", queue: true))
        }
        #expect(transport.writes.isEmpty)
        await session.detach()
        // The same journal under the mode it ran in: the message is queued.
        let (same, queue) = D.make(replay: Self.midTurn)
        try await same.start()
        #expect(try await same.send(codexInput("later", queue: true)) == .queued)
        #expect(queue.writes.map(\.line["method"]) == ["thread/queue/add"])
        await same.detach()
    }

    @Test func thePolicyIsUnknownAcrossAGapUnlessTheSameTurnStillRuns() async throws {
        // What is kept begins after a gap: a `turn/start` among the missing lines may have changed the policy.
        let (cut, _) = D.make(replay: L.cut([L.message("m", "x", turn: "turn-7")]))
        try await cut.start()
        #expect(await cut.appliedPolicy == nil)
        await #expect(throws: AgentFailure.refused(CodexSession.modeChangedMidTurn)) { _ = try await cut.send(codexInput("later", queue: true)) }
        await cut.detach()
        // Streamed pieces dropped inside one turn: the turn, and so its policy, is the same.
        let ring = TransportReplay(
            records: R.replay(Self.midTurn).records + [R.record(40, .agentToHost, L.message("msg-1", "done", turn: "turn-1"))],
            gaps: [26...30, 32...39], exit: nil)
        let (same, _) = D.make(replay: ring)
        try await same.start()
        #expect(await same.appliedPolicy == same.currentPolicy)
        await same.detach()
        // The next accepted `turn/start` after a gap makes it known again.
        let later = L.cut([Self.start(60, mode: .rules)]).records.dropLast() + [
            R.record(101, .hostToAgent, Self.start(60, mode: .rules)), R.record(102, .agentToHost, Self.accepted(60, turn: "turn-9")),
        ]
        let (known, _) = D.make(replay: TransportReplay(records: Array(later), gaps: [19...100], exit: nil))
        try await known.start()
        #expect(await known.appliedPolicy == known.currentPolicy)
        await known.detach()
    }

    @Test func aRetriedStartUnderAnotherModeLeavesThePolicyUnknown() async throws {
        // The first line went out in bypass and may have landed. The mode is plan by the time
        // the message is sent again: the same ids carry another policy now.
        let (session, transport) = try await D.launched(mode: .bypass)
        let message = UUID()
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go", id: message)) }
        try await session.apply(.mode(.plan))
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        // Which line Codex took is not known, so neither is what it runs with.
        #expect(await session.appliedPolicy == nil)
        await #expect(throws: AgentFailure.refused(CodexSession.modeChangedMidTurn)) { _ = try await session.send(codexInput("later", queue: true)) }
        let starts = transport.writes.filter { $0.line["method"] == "turn/start" }
        #expect(starts.count == 2 && starts[0].line["id"] == starts[1].line["id"] && starts[0].id == starts[1].id)
        await session.detach()
        // The same mode both times: the policy is the one both lines carried.
        let (same, again) = try await D.launched(mode: .bypass)
        again.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { _ = try await same.send(codexInput("go", id: message)) }
        #expect(try await same.send(codexInput("go", id: message)) == .startedTurn)
        #expect(await same.appliedPolicy == same.currentPolicy)
        #expect(await same.appliedPolicy != nil)
        await same.detach()
    }

    @Test func aCutJournalTakesThePolicyFromTheHostsRecord() async throws {
        // Idle, and what is kept is the pinned handshake and a gap: the journal no longer
        // says what Codex runs with. The host stored it and hands it back.
        let rules = CodexLaunch.policy(mode: .rules, folderTrusted: true)
        let stored = CodexPolicy(CodexSession.AppliedPolicy(approval: rules.approval, sandbox: rules.sandbox, collaboration: rules.collaboration))
        let replay = L.cut([])
        let (session, transport) = D.make(replay: replay, lastAppliedPolicy: stored)
        try await session.start()
        #expect(await session.appliedPolicy == session.currentPolicy)
        // A review starts a turn without a policy of its own: it is allowed.
        _ = try? await session.perform(.review(.uncommitted))
        #expect(transport.writes.contains { $0.line["method"] == "review/start" })
        await session.detach()
        // Without the record the policy is not known, and the review is refused.
        let (unknown, none) = D.make(replay: replay)
        try await unknown.start()
        #expect(await unknown.appliedPolicy == nil)
        await #expect(throws: AgentFailure.refused(CodexSession.modeChanged)) { _ = try await unknown.perform(.review(.uncommitted)) }
        #expect(none.writes.isEmpty)
        await unknown.detach()
        // A record that is not the spec's policy, or not one Octopod sends, allows nothing either.
        for record in [CodexPolicy(approval: "never", sandbox: "workspaceWrite", network: false, collaboration: "default"),
                       CodexPolicy(approval: "on-request", sandbox: "dangerFullAccess", network: false, collaboration: "default")] {
            let (other, _) = D.make(replay: replay, lastAppliedPolicy: record)
            try await other.start()
            await #expect(throws: AgentFailure.refused(CodexSession.modeChanged)) { _ = try await other.perform(.review(.uncommitted)) }
            await other.detach()
        }
        // The journal's own word wins over the record: a `turn/start` after the gap.
        let later = TransportReplay(records: replay.records + [
            R.record(101, .hostToAgent, Self.start(60, mode: .rules)), R.record(102, .agentToHost, Self.accepted(60, turn: "turn-9")),
        ], gaps: [19...100], exit: nil)
        let (journal, _) = D.make(replay: later, lastAppliedPolicy: CodexPolicy(approval: "never", sandbox: "workspaceWrite", network: false, collaboration: "default"))
        try await journal.start()
        #expect(await journal.appliedPolicy == journal.currentPolicy)
        await journal.detach()
    }

    @Test func aFoldTellsOnlyThePolicyItEndsWith() async throws {
        // The journal passes through plan mode and ends in `rules`. A host that stored the
        // plan policy on the way and then died would hand back a stale one.
        let replay = R.replay(Self.idle, then: [
            (.hostToAgent, Self.start(30, mode: .plan)), (.agentToHost, Self.accepted(30, turn: "turn-2")),
            (.agentToHost, L.turnStart("turn-2")), (.agentToHost, L.turnEnd("turn-2")),
            (.hostToAgent, Self.start(31, mode: .rules)), (.agentToHost, Self.accepted(31, turn: "turn-3")),
            (.agentToHost, L.turnStart("turn-3")),
        ])
        let (session, transport) = D.make(replay: replay)
        let events = CodexEvents(session.events)
        try await session.start()
        let rules = CodexPolicy(approval: "on-request", sandbox: "workspaceWrite", network: false, collaboration: "default")
        func told(_ all: [AgentEvent]) -> [CodexPolicy?] {
            all.compactMap { event -> CodexPolicy?? in if case .policy(let policy) = event { policy } else { nil } }
        }
        #expect(await events.wait { $0.contains(.turnStarted(id: "turn-3")) })
        #expect(told(events.all) == [rules])
        // It comes after everything the journal replayed.
        #expect(events.all.lastIndex(of: .policy(rules)).map { $0 > (events.all.lastIndex(of: .turnStarted(id: "turn-3")) ?? .max) } == true)
        // Live again, a change is told at once.
        transport.live.feed(L.turnEnd("turn-3"))
        #expect(await events.wait { L.turns($0).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)) })
        try await session.apply(.mode(.plan))
        _ = try await session.send(codexInput("plan it"))
        await session.detach()
        await events.waitForEnd()
        #expect(told(events.all).count == 2 && told(events.all).last??.collaboration == "plan")
        // A journal alone tells its last policy too, and one that never loaded a thread tells none.
        let (alone, _) = D.make(replay: nil)
        try await alone.restore(from: replay)
        #expect(told(await R.allEvents(alone)) == [rules])
        let (empty, _) = D.make(replay: TransportReplay(records: [], gaps: [1...9], exit: nil))
        _ = await D.failure { try await empty.start() }
        #expect(told(await R.allEvents(empty)).isEmpty)
    }

    @Test func everyChangeOfThePolicyIsToldToTheHost() async throws {
        let (session, transport) = try await D.launched(mode: .rules)
        let events = CodexEvents(session.events)
        try await session.apply(.mode(.plan))
        _ = try await session.send(codexInput("plan it"))
        transport.live.feed(L.turnEnd())
        try await session.apply(.mode(.rules))
        _ = try await session.send(codexInput("again"))
        _ = try await session.send(codexInput("and more"))
        await session.detach()
        await events.waitForEnd()
        let told = events.all.compactMap { event -> CodexPolicy?? in if case .policy(let policy) = event { policy } else { nil } }
        // The thread's load, the turn in plan mode, the turn back in `rules`; a steer changes nothing.
        #expect(told == [
            CodexPolicy(approval: "on-request", sandbox: "workspaceWrite", network: false, collaboration: "default"),
            CodexPolicy(approval: "on-request", sandbox: "readOnly", network: false, collaboration: "plan"),
            CodexPolicy(approval: "on-request", sandbox: "workspaceWrite", network: false, collaboration: "default"),
        ])
        // What is told can be stored and read back as it is.
        let stored = try JSONEncoder().encode(told.compactMap { $0 })
        #expect(try JSONDecoder().decode([CodexPolicy].self, from: stored) == told.compactMap { $0 })
        #expect(told.compactMap { $0?.applied }.count == 3)
        #expect(CodexPolicy(approval: "on-request", sandbox: "readOnly", network: true, collaboration: "plan").applied?.sandbox == .readOnly(network: true))
        #expect(CodexPolicy(approval: "on-request", sandbox: "readOnly", network: false, collaboration: "pair").applied == nil)
        #expect(CodexPolicy(approval: "untrusted", sandbox: "readOnly", network: false, collaboration: "plan").applied == nil)
    }

    // MARK: The queue

    @Test func aQueuedMessageIsKnownAgainAndCanBeTakenBack() async throws {
        let replay = R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30)), (.agentToHost, Self.queueAdded(30))])
        let (session, transport) = D.make(replay: replay)
        L.answerOnly(transport.live, "thread/queue/delete", with: ["deleted": true])
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await events.wait { Self.states($0) == [.inputState(clientId: Self.queuedMessage, .queued)] })
        #expect(transport.writes.isEmpty)
        // The user takes it back: Codex's own id for the entry comes from the journal.
        try await session.cancelInput(Self.queuedMessage)
        #expect(transport.writes.map(\.line["params"]) == [["threadId": .string(H.thread), "queuedSubmissionId": "queued-1"]])
        #expect(await events.wait { Self.states($0).last == .inputState(clientId: Self.queuedMessage, .dropped) })
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await session.cancelInput(Self.queuedMessage) }
        await session.detach()
    }

    @Test func aQueuedMessageIsTakenBackWhenTheModeChanges() async throws {
        let replay = R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30)), (.agentToHost, Self.queueAdded(30))])
        // After the restore, as live.
        let (session, transport) = D.make(replay: replay)
        L.answerOnly(transport.live, "thread/queue/delete", with: ["deleted": true])
        let events = CodexEvents(session.events)
        try await session.start()
        try await session.apply(.mode(.plan))
        #expect(transport.writes.map(\.line["method"]) == ["thread/queue/delete"])
        #expect(await events.wait { Self.states($0).last == .inputState(clientId: Self.queuedMessage, .dropped) })
        await session.detach()
        // And at the restore itself, when the spec's mode is no longer the one it was queued under.
        let (changed, taken) = D.make(replay: replay, mode: .plan)
        L.answerOnly(taken.live, "thread/queue/delete", with: ["deleted": true])
        let later = CodexEvents(changed.events)
        try await changed.start()
        #expect(taken.writes.map(\.line["method"]) == ["thread/queue/delete"])
        #expect(await later.wait { Self.states($0) == [.inputState(clientId: Self.queuedMessage, .queued), .inputState(clientId: Self.queuedMessage, .dropped)] })
        await changed.detach()
    }

    @Test func whatTheJournalSaysOfTheQueueIsFolded() async throws {
        let delete: JSONValue = ["id": 31, "method": "thread/queue/delete", "params": ["threadId": .string(H.thread), "queuedSubmissionId": "queued-1"]]
        let other = UUID()
        let replay = R.replay(Self.midTurn, then: [
            (.hostToAgent, Self.queueAdd(30)), (.agentToHost, Self.queueAdded(30)),
            // Taken back by the earlier host: the message is dropped, as it was then.
            (.hostToAgent, delete), (.agentToHost, ["id": 31, "result": ["deleted": true]]),
            // A second delete of the same entry, one that deleted nothing, one that names no entry.
            (.hostToAgent, ["id": 32, "method": "thread/queue/delete", "params": ["queuedSubmissionId": "queued-1"]]),
            (.agentToHost, ["id": 32, "result": ["deleted": true]]),
            (.hostToAgent, ["id": 33, "method": "thread/queue/delete", "params": ["queuedSubmissionId": "queued-9"]]),
            (.agentToHost, ["id": 33, "result": ["deleted": false]]),
            (.hostToAgent, ["id": 34, "method": "thread/queue/delete", "params": [:]]),
            // An add that was refused, and one whose message has no id: nothing waits.
            (.hostToAgent, Self.queueAdd(35, other)), (.agentToHost, ["id": 35, "error": ["code": -32_000, "message": "full"]]),
            (.hostToAgent, ["id": 36, "method": "thread/queue/add", "params": ["clientUserMessageId": "not-a-uuid"]]),
        ])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(await session.queued.isEmpty)
        #expect(await session.queueing.isEmpty)
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await session.cancelInput(Self.queuedMessage) }
        #expect(transport.writes.isEmpty)
        await session.detach()
        let states = Self.states(await R.allEvents(session))
        #expect(states == [.inputState(clientId: Self.queuedMessage, .queued), .inputState(clientId: Self.queuedMessage, .dropped)])
    }

    @Test func aQueuedMessageCodexTookStartsTheUsersTurn() async throws {
        // The turn ends, Codex takes the message from the queue and starts a turn with it.
        let taken = L.note("item/completed", [
            "item": ["type": "userMessage", "id": "item-9", "clientId": .string(Self.queuedMessage.uuidString.lowercased()), "content": [["type": "text", "text": "later"]]],
            "threadId": .string(H.thread), "turnId": "turn-2",
        ])
        let replay = R.replay(Self.midTurn, then: [
            (.hostToAgent, Self.queueAdd(30)), (.agentToHost, Self.queueAdded(30)), (.agentToHost, L.turnEnd("turn-1")),
            (.agentToHost, L.turnStart("turn-2")), (.agentToHost, taken), (.agentToHost, L.turnEnd("turn-2")),
        ])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(await session.queued.isEmpty)
        await session.detach()
        let events = await R.allEvents(session)
        #expect(L.turns(events).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        // Nothing was interrupted while the journal was read.
        #expect(!transport.writes.contains { $0.line["method"] == "turn/interrupt" })
    }

    @Test func aQueueAddWithoutItsAnswerIsFinishedLiveOrForgotten() async throws {
        // The journal ends at the add. Its answer comes after the restore.
        let (session, transport) = D.make(replay: R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30))]))
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await session.queueing == [Self.queuedMessage.uuidString.lowercased()])
        transport.live.feed(Self.queueAdded(30))
        #expect(await events.wait { Self.states($0) == [.inputState(clientId: Self.queuedMessage, .queued)] })
        #expect(await session.queueing.isEmpty)
        #expect(await session.queued.count == 1)
        await session.detach()
        // A line that was too long to keep may have been the answer: the add is no longer waited for.
        let dropped = R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30))], drops: [JournalDrop(seq: 27, bytes: 9)])
        let (lost, _) = D.make(replay: dropped)
        try await lost.start()
        #expect(await lost.queueing.isEmpty)
        #expect(await lost.journaledExtras.isEmpty)
        await lost.detach()
        // So many requests after it that it is no longer remembered.
        let many = (0..<CodexSession.maxJournaledRequests).map { (JournalRecord.Direction.hostToAgent, ["id": .number(Double(100 + $0)), "method": "thread/read"] as JSONValue) }
        let (crowded, _) = D.make(replay: R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30))] + many))
        try await crowded.start()
        #expect(await crowded.queueing.isEmpty)
        #expect(await crowded.journaledExtras.isEmpty)
        await crowded.detach()
    }

    // MARK: Sent again

    @Test func aQueuedMessageThatIsSentAgainIsQueuedOnce() async throws {
        // In the journal, accepted: nothing is written.
        let replay = R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30)), (.agentToHost, Self.queueAdded(30))])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(try await session.send(codexInput("later", queue: true, id: Self.queuedMessage)) == .queued)
        #expect(transport.writes.isEmpty)
        // Live: the add goes out under the message's own id, and a second send writes nothing.
        let message = UUID()
        #expect(try await session.send(codexInput("more", queue: true, id: message)) == .queued)
        #expect(try await session.send(codexInput("more", queue: true, id: message)) == .queued)
        #expect(transport.writes.map(\.id) == [message] && transport.writes.first?.line["method"] == "thread/queue/add")
        await session.detach()
    }

    @Test func aQueueAddOrASteerWhoseFateIsUnknownIsWrittenAgainAsItWas() async throws {
        // The journal ends at a `thread/queue/add` and at a `turn/steer`; a line that was too
        // long to keep may have been either answer.
        let steered = UUID()
        let replay = R.replay(Self.midTurn, then: [(.hostToAgent, Self.queueAdd(30)), (.hostToAgent, L.steer(31, steered))], drops: [JournalDrop(seq: 28, bytes: 9)])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(try await session.send(codexInput("later", queue: true, id: Self.queuedMessage)) == .queued)
        #expect(try await session.send(codexInput("more", id: steered)) == .injected)
        // The same JSON-RPC ids and write ids as the journal's lines: a broker drops what it has.
        #expect(transport.writes.map(\.line["id"]) == [30, 31])
        #expect(transport.writes.map(\.line["method"]) == ["thread/queue/add", "turn/steer"])
        #expect(transport.writes.last?.line["params"]?["expectedTurnId"] == "turn-1")
        #expect(transport.writes.map(\.id) == [Self.queuedMessage, steered])
        await session.detach()
        // A steer line that names no turn is not a message's line.
        let odd: JSONValue = ["id": 31, "method": "turn/steer", "params": ["clientUserMessageId": .string(steered.uuidString.lowercased())]]
        let (other, plain) = D.make(replay: R.replay(Self.midTurn, then: [(.hostToAgent, odd), (.agentToHost, ["id": 31, "result": [:]])]))
        try await other.start()
        #expect(try await other.send(codexInput("more", id: steered)) == .injected)
        #expect(plain.writes.count == 1 && plain.writes.first?.line["id"] != 31)
        await other.detach()
    }

    @Test func aLiveMessageThatIsSentAgainIsNotWrittenAgain() async throws {
        let (session, transport) = try await D.launched()
        let first = UUID()
        let second = UUID()
        #expect(try await session.send(codexInput("go", id: first)) == .startedTurn)
        #expect(try await session.send(codexInput("more", id: second)) == .injected)
        let written = transport.writes.count
        #expect(try await session.send(codexInput("go", id: first)) == .startedTurn)
        #expect(try await session.send(codexInput("more", id: second)) == .injected)
        #expect(transport.writes.count == written)
        await session.detach()
    }

    @Test func aLiveWriteThatReachedNothingIsWrittenFreshAndOneThatMayHaveLandedIsRepeated() async throws {
        let (session, transport) = try await D.launched()
        let message = UUID()
        // Refused by the broker: nothing reached the process, so the next send is a new line.
        transport.failWrites([.writeFailed(errno: EDQUOT)])
        await #expect(throws: AgentFailure.refused("journal full")) { _ = try await session.send(codexInput("go", id: message)) }
        // Lost with the link: it may have landed, so the next send repeats the same line.
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go", id: message)) }
        #expect(try await session.send(codexInput("go", id: message)) == .startedTurn)
        let starts = transport.writes.filter { $0.line["method"] == "turn/start" }
        #expect(starts.map(\.id) == Array(repeating: CodexSession.derivedId("start", message.uuidString.lowercased(), ""), count: 3))
        #expect(starts[0].line["id"] != starts[1].line["id"] && starts[1].line["id"] == starts[2].line["id"])
        await session.detach()
    }
}
