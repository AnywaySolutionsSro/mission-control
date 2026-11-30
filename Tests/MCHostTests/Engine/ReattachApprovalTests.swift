import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I6: approvals of a session restored from its broker's journal (spec §6a.2, §7a rows 1–2).
@Suite(.timeLimit(.minutes(1)))
struct ReattachApprovalTests {
    private let r1 = AgentRequestID(raw: "r1")

    /// A first host whose session's agent asked `request`, which is pending; then the host
    /// crashes and a second one restores the session, whose journal shows the request
    /// (`replay`) and in which the agent waits on `open`.
    private func restart(
        _ rig: DurableRig, request: ApprovalRequest = Asked.tool(), replay: [AgentEvent]? = nil,
        open: [AgentRequestID]? = nil, answered: [AgentRequestID] = [], beforeCrash: (DurableRig.Host, DecisionRecord) async throws -> Void = { _, _ in }
    ) async throws -> (DurableRig.Host, DecisionRecord, String) {
        try await restartCounting(rig, request: request, replay: replay, open: open, answered: answered, beforeCrash: beforeCrash).host
    }

    /// `restart`, and how many pushes had been sent before the second host started.
    private func restartCounting(
        _ rig: DurableRig, request: ApprovalRequest = Asked.tool(), replay: [AgentEvent]? = nil,
        open: [AgentRequestID]? = nil, answered: [AgentRequestID] = [], beforeCrash: (DurableRig.Host, DecisionRecord) async throws -> Void = { _, _ in }
    ) async throws -> (host: (DurableRig.Host, DecisionRecord, String), posted: Int) {
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [request.id])
        one.emit(.turnStarted(id: "t"))
        one.emit(.approval(request))
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        let pending = try #require(rig.pendingDecisions().first)
        try await beforeCrash(first, pending)
        let shown = replay ?? [.ready(DurableRig.ready), .turnStarted(id: "t"), .approval(request)]
        let waiting = open ?? [request.id]
        rig.agents.prepare = { stub in
            stub.replay = shown
            stub.setRequests(open: waiting, answered: answered)
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        // The first host's push of the request has gone out.
        #expect(await eventually { !rig.poster.posted.isEmpty })
        let posted = rig.poster.posted.count
        let second = try await rig.host()
        return ((second, pending, id), posted)
    }

    @Test func anOpenApprovalSurvivesAndIsAnsweredExactlyOnce() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let ((second, pending, id), posted) = try await restartCounting(rig)
        // The same record, still pending, held again: no new decision, no push.
        #expect(rig.pendingDecisions().map(\.id) == [pending.id])
        #expect(rig.status(id) == .waitingOnMe)
        #expect(rig.poster.posted.count == posted)
        let two = try #require(rig.agents.last(of: id))
        #expect(await second.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [])
        #expect(two.answers.map(\.0) == [r1])
        #expect(two.answers.first?.1 == .allow(scope: .once, switchMode: nil))
        // Deciding again changes nothing and answers nothing.
        _ = await second.engine.handle(.decide(id: pending.id, verdict: .deny, message: nil))
        #expect(two.answers.count == 1)
        #expect(rig.status(id) == .working)
    }

    @Test func aDecisionMadeButNotDeliveredIsDeliveredAfterTheRestart() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (_, pending, id) = try await restart(rig) { first, pending in
            // Decided in the store; the host dies before the answer is written.
            try #require(rig.agents.all.last).holdsAnswers = true
            let deciding = Task { await first.engine.handle(.decide(id: pending.id, verdict: .deny, message: "no")) }
            #expect(await eventually { (try? rig.store.decision(id: pending.id))?.status == .denied })
            // The host dies: its call ends, and nothing of it runs on beside the next host.
            deciding.cancel()
            _ = await deciding.value
            // A dead host asks nothing again: the restore alone decides what is pending.
            #expect(rig.pendingDecisions().isEmpty)
        }
        let two = try #require(rig.agents.last(of: id))
        #expect(await eventually { two.answers.count == 1 })
        #expect(two.answers.first?.1 == .deny(message: "no"))
        #expect(try rig.store.decision(id: pending.id)?.status == .denied)
        #expect(rig.pendingDecisions().isEmpty)
        #expect(rig.lines.contains("delivered a decision of session \(id) that the last run did not"))
    }

    @Test func anAllowIsGivenAgainOnlyAsASingleAllow() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let request = Asked.tool(sessionScope: true)
        let (_, _, id) = try await restart(rig, request: request) { first, pending in
            try #require(rig.agents.all.last).holdsAnswers = true
            let deciding = Task {
                await first.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil, scope: .session))
            }
            #expect(await eventually { (try? rig.store.decision(id: pending.id))?.status == .allowed })
            // The host dies: its call ends, and nothing of it runs on beside the next host.
            deciding.cancel()
            _ = await deciding.value
        }
        let two = try #require(rig.agents.last(of: id))
        #expect(await eventually { two.answers.count == 1 })
        #expect(two.answers.first?.1 == .allow(scope: .once, switchMode: nil))
    }

    @Test func aRequestTheJournalShowsAnsweredIsLeftAndItsCardExpires() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (second, pending, id) = try await restart(rig, open: [], answered: [r1])
        let two = try #require(rig.agents.last(of: id))
        #expect(two.answers.isEmpty)
        let expired = try #require(try rig.store.decision(id: pending.id))
        #expect(expired.status == .expired)
        #expect(expired.reason == HostEngine.closedOnRestoreReason)
        #expect(rig.status(id) == .working)
        #expect(await second.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) != [])
        #expect(two.answers.isEmpty)
    }

    @Test func anOpenRequestTheLastHostNeverStoredIsAskedQuietly() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let fresh = Asked.tool(id: "r2")
        let replay: [AgentEvent] = [.ready(DurableRig.ready), .turnStarted(id: "t"), .approval(Asked.tool()), .approval(fresh)]
        let ((_, pending, id), posted) = try await restartCounting(rig, replay: replay, open: [r1, fresh.id])
        let decisions = rig.pendingDecisions()
        #expect(decisions.count == 2)
        #expect(decisions.contains { $0.id == pending.id })
        #expect(rig.status(id) == .waitingOnMe)
        #expect(rig.poster.posted.count == posted)
    }

    @Test func aRequestWithdrawnInTheReplayIsNotSettled() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let replay: [AgentEvent] = [.ready(DurableRig.ready), .turnStarted(id: "t"), .approval(Asked.tool()), .approvalCancelled(r1)]
        let (_, pending, _) = try await restart(rig, replay: replay)
        #expect(try rig.store.decision(id: pending.id)?.status == .expired)
    }

    @Test func aRequestAskedAgainUnderItsIdIsANewCard() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        // The agent reused the id for another request: its digest differs.
        let other = ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .tool(name: "Bash", input: ["command": "rm -rf build"]), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true, digest: "digest-of-another-request")
        let replay: [AgentEvent] = [.ready(DurableRig.ready), .turnStarted(id: "t"), .approval(Asked.tool()), .approval(other)]
        let (_, pending, _) = try await restart(rig, request: Asked.tool(), replay: replay)
        #expect(try rig.store.decision(id: pending.id)?.status == .expired)
        let now = try #require(rig.pendingDecisions().first)
        #expect(now.id != pending.id)
        #expect(now.detail.contains("rm -rf build"))
    }

    @Test func anExpiredDecisionWhoseRequestStillWaitsGetsANo() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (_, _, id) = try await restart(rig) { _, pending in
            try rig.store.expire(id: pending.id, at: rig.clock.now, reason: "test")
        }
        let two = try #require(rig.agents.last(of: id))
        #expect(await eventually { two.answers.count == 1 })
        #expect(two.answers.first?.1 == .deny(message: nil))
    }

    @Test func aRedeliveryTheAgentRefusesIsShown() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [r1])
        one.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        let pending = try #require(rig.pendingDecisions().first)
        try rig.store.expire(id: pending.id, at: rig.clock.now, reason: "test")
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .approval(Asked.tool())]
            stub.setRequests(open: [AgentRequestID(raw: "r1")])
            stub.answerRefusal = .notRunning
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(rig.lines.contains("was not delivered after the restore"))
        #expect(await rig.timelineIds(id, on: second).last?.hasPrefix(HostEngine.noticePrefix) == true)
    }

    @Test func redeliveryNeverWidensAnAnswer() throws {
        let request = Asked.tool()
        let base = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: "x", toolName: "Bash", headline: "h",
            detail: ApprovalBroker.shown(request).detail, status: .allowed, decidedBy: .user, reason: nil,
            createdAt: Date(timeIntervalSince1970: 1), decidedAt: Date(timeIntervalSince1970: 2))
        #expect(HostEngine.redelivery(of: base, for: request) == .allow(scope: .once, switchMode: nil))
        let denied = base.resolved(as: .denied, by: .user, question: nil)
        #expect(HostEngine.redelivery(of: denied, for: request) == .deny(message: nil))
        let expired = base.resolved(as: .expired, by: .user, question: nil)
        #expect(HostEngine.redelivery(of: expired, for: request) == .deny(message: nil))
        // A changed request is no longer what was allowed.
        #expect(HostEngine.redelivery(of: base, for: Asked.bash("rm -rf /")) == .deny(message: nil))
        // A question with a secret item: its typed answer was never stored.
        let secret = QuestionPrompt(items: [
            QuestionItem(question: "Token?", header: "Token", options: [], multiSelect: false, secret: true),
        ], answers: [QuestionAnswer(selected: [], other: HostEngine.secretPlaceholder)])
        let asked = ApprovalRequest(
            id: AgentRequestID(raw: "q"), kind: .question(secret, raw: [:]), toolUseId: nil, cwd: nil, offersSessionScope: false,
            alwaysEscalate: false, readable: true)
        let answered = base.resolved(as: .allowed, by: .user, question: secret)
        #expect(HostEngine.redelivery(of: answered, for: asked) == .skipQuestion)
    }

    @Test func aRequestThatCannotBeLinkedIsDenied() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.rawDatabase.execute("DROP TABLE decision_requests")
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [r1])
        one.emit(.approval(Asked.tool()))
        #expect(await eventually { one.answers.count == 1 })
        #expect(one.answers.first?.1 == .deny(message: HostEngine.unrecordedDenial))
        #expect(rig.pendingDecisions().isEmpty)
        #expect(rig.lines.contains("could not be linked"))
    }

    @Test func linksThatCannotBeReadLeaveEveryRequestAskedAgain() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (_, pending, id) = try await restart(rig) { _, _ in
            try rig.store.rawDatabase.execute("ALTER TABLE decision_requests RENAME TO gone")
        }
        #expect(rig.lines.contains("reading the decisions of restored session \(id) failed"))
        let after = try rig.store.decision(id: pending.id)
        #expect(after?.status == .expired, "\(String(describing: after)) \(rig.lines.all)")
    }

    @Test func aRequestOfAnotherProcessNeverMeetsAnEarlierProcesssDecision() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        // The first process asked id r1 / digest-of-r1 and was allowed; then the agent was
        // resumed as a new process while the host was down, and asks r1 / digest-of-r1 again.
        let ((_, pending, id), posted) = try await restartCounting(rig) { first, pending in
            _ = await first.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil))
            rig.brokers.process = ProcessIdentity(pid: 4_300_009, pgid: 4_300_009, startedAt: Date(timeIntervalSince1970: 1_800_000_100))
        }
        #expect(try rig.store.decision(id: pending.id)?.status == .allowed)
        let two = try #require(rig.agents.last(of: id))
        #expect(two.answers.isEmpty)
        let fresh = try #require(rig.pendingDecisions().first)
        #expect(fresh.id != pending.id)
        #expect(rig.status(id) == .waitingOnMe)
        // The restore pushes nothing, not even for the fresh card.
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.poster.posted.count == posted)
    }

    @Test func aRequestThatComesWhileTheRestoreSettlesIsAskedAsALiveOne() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let late = Asked.tool(id: "r7")
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .turnStarted(id: "t")]
            stub.setRequests(open: [late.id])
            stub.onOpenRequests = { stub.emit(.approval(late)) }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let posted = rig.poster.posted.count
        _ = try await rig.host()
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        #expect(rig.status(id) == .waitingOnMe)
        // A live request: its card is pushed.
        #expect(await eventually { rig.poster.posted.count == posted + 1 })
    }

    // MARK: While the restore settles

    /// A first host's session whose agent asked r1, pending; a second host restores it, and
    /// `asked` runs on that host's engine while it waits for the agent's open requests.
    private func restartActing(
        _ rig: DurableRig, while asked: @escaping @Sendable (HostEngine, DecisionRecord, String) async -> Void
    ) async throws -> (DurableRig.Host, DecisionRecord, String) {
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [r1])
        one.emit(.turnStarted(id: "t"))
        one.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        let pending = try #require(rig.pendingDecisions().first)
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .turnStarted(id: "t"), .approval(Asked.tool())]
            stub.setRequests(open: [AgentRequestID(raw: "r1")])
            stub.whileAskedForOpenRequests = {
                guard let engine = rig.latest.withLock({ $0 }) else { return }
                await asked(engine, pending, id)
            }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        return (try await rig.host(), pending, id)
    }

    @Test func aRequestHeldMeanwhileUnderAnotherDecisionGivesWayToItsStoredOne() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (second, pending, id) = try await restartActing(rig) { engine, _, id in
            _ = await engine.hold(Asked.tool(), as: UUID(), for: id)
        }
        // The card the user had holds the request again; the other decision lets go of it.
        #expect(rig.pendingDecisions().map(\.id) == [pending.id])
        let two = try #require(rig.agents.last(of: id))
        #expect(await second.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [])
        #expect(two.answers.map(\.0) == [r1])
        #expect(two.answers.first?.1 == .allow(scope: .once, switchMode: nil))
    }

    @Test func aRestoredRequestThatCannotBeHeldIsDenied() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        // Its stored decision already holds another request: it never names a second one.
        let (_, _, id) = try await restartActing(rig) { engine, pending, id in
            _ = await engine.hold(Asked.tool(id: "r9"), as: pending.id, for: id)
        }
        let two = try #require(rig.agents.last(of: id))
        #expect(await eventually { two.answers.count == 1 })
        #expect(two.answers.first?.0 == r1)
        #expect(two.answers.first?.1 == .deny(message: HostEngine.notHeldDenial))
        #expect(rig.lines.contains("could not be held, so it is denied"))
    }

    @Test func aSessionRemovedWhileItsRestoreSettlesHoldsNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let store = rig.store
        let (_, pending, id) = try await restartActing(rig) { _, _, id in
            try? store.removeSession(id: id)
        }
        let two = try #require(rig.agents.last(of: id))
        #expect(two.answers.isEmpty)
        #expect(try rig.store.decision(id: pending.id)?.status != .pending)
        #expect(rig.pendingDecisions().isEmpty)
    }

    @Test func aDriverThatCannotCountItsReplayIsSettledAtOnceAndALateRequestIsAskedLive() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let late = Asked.tool(id: "r7")
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready)]
            stub.setRequests(open: [late.id])
            stub.whileAskedForOpenRequests = {
                stub.emit(.approval(late))
                // The gate is shut while the restore settles: the request waits for it.
                _ = await eventually { await rig.latest.withLock { $0 }?.replayedCount(id) == 1 }
            }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let posted = rig.poster.posted.count
        _ = try await rig.host(runtime: rig.uncountedRuntime)
        // Asked as a live request once the gate opened: a card, and its push.
        #expect(rig.pendingDecisions().count == 1)
        #expect(rig.status(id) == .waitingOnMe)
        #expect(await eventually { rig.poster.posted.count == posted + 1 })
    }

    @Test func aLateRequestOfASessionRemovedMeanwhileIsNotAsked() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let late = Asked.tool(id: "r7")
        let store = rig.store
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready)]
            stub.setRequests(open: [late.id])
            stub.whileAskedForOpenRequests = {
                stub.emit(.approval(late))
                _ = await eventually { await rig.latest.withLock { $0 }?.replayedCount(id) == 1 }
                try? store.removeSession(id: id)
            }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let posted = rig.poster.posted.count
        _ = try await rig.host(runtime: rig.uncountedRuntime)
        #expect(rig.pendingDecisions().isEmpty)
        #expect(rig.poster.posted.count == posted)
    }

    @Test func aReplayKeepsABoundedNumberOfRequests() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        for index in 0...HostEngine.maxReplayedRequests {
            await host.engine.replayedRequest(Asked.tool(id: "r\(index)"), of: "s")
        }
        #expect(await host.engine.replayedCount("s") == HostEngine.maxReplayedRequests)
        #expect(rig.lines.contains("a replayed request of session s was not kept: too many"))
        // One sent again under a kept id replaces it, and is kept.
        await host.engine.replayedRequest(Asked.tool(id: "r0"), of: "s")
        #expect(await host.engine.replayedCount("s") == HostEngine.maxReplayedRequests)
    }

    @Test func aDeniedDecisionThatNoLongerFitsIsRefusedWithItsReason() {
        let request = Asked.tool()
        let denied = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: "x", toolName: "Bash", headline: "h",
            detail: ApprovalBroker.shown(request).detail, status: .denied, decidedBy: .user, reason: "not now",
            createdAt: Date(timeIntervalSince1970: 1), decidedAt: Date(timeIntervalSince1970: 2))
        #expect(HostEngine.redelivery(of: denied, for: Asked.bash("rm -rf /")) == .deny(message: "not now"))
        // A record that carries a secret answer is never given again: refused, with the user's reason.
        let secret = QuestionPrompt(items: [
            QuestionItem(question: "Token?", header: "Token", options: [], multiSelect: false, secret: true),
        ], answers: [QuestionAnswer(selected: [], other: HostEngine.secretPlaceholder)])
        let withSecret = denied.resolved(as: .denied, by: .user, question: secret)
        #expect(HostEngine.redelivery(of: withSecret, for: request) == .deny(message: "not now"))
    }

    @Test func aStoreThatCannotListDecisionsDuringARestoreAnswersNothingItCannotShow() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [r1])
        one.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        let store = rig.store
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .approval(Asked.tool())]
            stub.setRequests(open: [AgentRequestID(raw: "r1")])
            // The decisions cannot be read from the moment the agent is attached.
            stub.onAttach = { try? store.rawDatabase.execute("ALTER TABLE decisions RENAME TO gone") }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        _ = try await rig.host()
        let two = try #require(rig.agents.last(of: id))
        // Nothing can be shown or recorded: the request is denied, never left without a card.
        #expect(await eventually { two.answers.count == 1 })
        guard case .deny? = two.answers.first?.1 else {
            Issue.record("not denied: \(two.answers)")
            return
        }
    }
}
