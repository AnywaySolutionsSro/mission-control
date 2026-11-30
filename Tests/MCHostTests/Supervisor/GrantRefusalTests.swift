import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The refusal and failure branches of standing grants: a store that cannot be read or
/// written never gives, uses or widens a grant; every refusal says so and leaves the card.
@Suite(.timeLimit(.minutes(1))) struct GrantRefusalTests {
    typealias T = SupervisorGrantServiceTests

    /// Renames `table` and leaves a view of the same name with none of its columns: every
    /// read and write of it fails, and the schema's `CREATE … IF NOT EXISTS` passes over it.
    static func breakTable(_ table: String, in store: Store) throws {
        try store.rawDatabase.execute("ALTER TABLE \(table) RENAME TO kept_\(table)")
        try store.rawDatabase.execute("CREATE VIEW \(table) AS SELECT 1 AS id")
    }

    static func logged(_ rig: GrantRig, _ prefix: String) -> Bool {
        rig.logs.withLock { $0 }.contains { $0.hasPrefix(prefix) }
    }

    // MARK: Messages

    @Test func theGrantsNeedAClientAndTakeOnlyGrantMessages() async throws {
        try await withGrantRig { rig in
            #expect(await rig.service.handle(.openGrants, client: nil) == [.error("no client channel")])
            #expect(await rig.service.handleGrants(.supervisorHelping, client: nil) == [.error("not a grant message")])
            let grant = try await rig.give(.controlOwnSessions)
            guard case .auditEntries(let rows)? = await rig.service.handle(.auditEntries, client: nil).first else {
                Issue.record("no audit entries")
                return
            }
            #expect(rows.map(\.kind) == [.given] && rows.first?.grant.id == grant.id)
        }
    }

    // MARK: Giving and revoking

    @Test func aGrantTheStoreCannotWriteIsNotGiven() async throws {
        try await withGrantRig { rig in
            _ = try rig.grantStore.live(now: rig.clock.now)
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_grants BEFORE INSERT ON supervisor_grants BEGIN SELECT RAISE(ABORT, 'full'); END")
            let draft = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: rig.path, durationSeconds: 3_600))
            #expect(await rig.service.handle(.giveGrant(draft: draft), client: nil) == [.error(SupervisorService.grantNotGiven)])
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(Self.logged(rig, "supervisor: cannot give a grant"))
        }
    }

    @Test func aRevokeTheStoreCannotWriteSaysSoAndInterruptsNothing() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            rig.sessionStates.withLock { $0[own] = .working }
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_revoke BEFORE UPDATE OF revoked_at ON supervisor_grants BEGIN SELECT RAISE(ABORT, 'locked'); END")
            let reply = await rig.service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil)
            #expect(reply == [.error(HostErrorText.storeFailure)])
            #expect(!rig.sent.contains(.interrupt(sessionId: own)))
            #expect(try rig.grantStore.live(now: rig.clock.now).count == 1)
            #expect(Self.logged(rig, "supervisor: cannot revoke grants"))
        }
    }

    @Test func aRevokeWhoseBoardCannotBeReadStillInterruptsTheGrantsOwnSessions() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            rig.sessionStates.withLock { $0[own] = .working }
            try await rig.give(.controlOwnSessions)
            _ = try BoardStore(store: rig.store).board()
            try Self.breakTable("supervisor_goals", in: rig.store)
            #expect(await rig.service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil) == [])
            // A grant for no goal owns what it started without the board.
            #expect(rig.sent.last == .interrupt(sessionId: own))
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
        }
    }

    @Test func aRevokeWhoseStartsCannotBeReadEndsTheGrantsAndInterruptsNothing() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            rig.sessionStates.withLock { $0[own] = .working }
            let sent = rig.sent.count
            try Self.breakTable("supervisor_proposals", in: rig.store)
            #expect(await rig.service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil) == [])
            #expect(rig.sent.count == sent)
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            // What clients are shown: grants on, and nothing the store could not read.
            let state = await rig.service.grantsState()
            #expect(state.enabled && state.live.isEmpty && state.sessions.isEmpty)
            #expect(Self.logged(rig, "supervisor: cannot read the grants:"))
        }
    }

    // MARK: The gate

    @Test func whenTheGrantsCannotBeReadEveryProposalIsACard() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            try await rig.give(T.messages)
            try Self.breakTable("supervisor_grants", in: rig.store)
            let verdict = await rig.service.grantVerdict(for: .replyToSession(sessionId: own, text: "Carry on"), project: rig.path)
            #expect(verdict == .card)
            #expect(Self.logged(rig, "supervisor: cannot ask the grant gate"))
            #expect(await rig.service.grantActivity().isEmpty)
            #expect(Self.logged(rig, "supervisor: cannot read the grants' audit"))
            #expect(await !rig.service.grantMayAct(UUID()))
        }
    }

    @Test func aGoalsGrantStartsOnlyThatGoalsSteps() async throws {
        try await withGrantRig { rig in
            let board = BoardStore(store: rig.store)
            func plan(_ title: String) throws -> GoalWithSteps {
                try board.save(
                    PlanDraft(goalId: nil, goalTitle: title, projectPath: rig.path, steps: [DraftStep(title: "One", workflow: .implement)],
                              baseRevision: nil), id: UUID(), at: rig.clock.now)
            }
            let (ours, other) = (try plan("Ship"), try plan("Polish"))
            let grant = try await rig.give(T.sessions, goal: ours.goal.id)
            let theirs = try await rig.propose(.startBrief(rig.brief("Polish it", step: other.steps[0].id)))
            #expect(try rig.record(of: theirs)?.state == .open)
            let mine = try await rig.propose(.startBrief(rig.brief(step: ours.steps[0].id)))
            #expect(try rig.record(of: mine)?.doneBy == .grant(grant.id))
            #expect(rig.sent.count == 1)
        }
    }

    @Test func aGrantOwnsOnlyTheSessionsItsKindStartedInItsProject() throws {
        let project = GrantGateTests.project
        let goal = GrantGateTests.uuid(30), otherGoal = GrantGateTests.uuid(31)
        let step = GrantGateTests.uuid(40), otherStep = GrantGateTests.uuid(41)
        let goals = [step: goal, otherStep: otherGoal]
        func started(
            _ session: String, _ action: ThreadAction, brief: Int = 0, thread: String = project,
            doneBy: SupervisorProposal.Actor? = .grant(GrantGateTests.uuid(9))
        ) -> ProposalStore.StartedBrief {
            let proposal = SupervisorProposal(id: UUID(), messageId: UUID(), action: action, state: .done, doneBy: doneBy)
            return ProposalStore.StartedBrief(record: ProposalStore.Record(proposal: proposal, thread: thread), brief: brief, sessionId: session)
        }
        let brief = ThreadAction.startBrief(GrantGateTests.brief(step: step))
        let all = [
            started("elsewhere", brief, thread: "/projects/other"),
            started("by-grant", .startBrief(GrantGateTests.brief())),
            started("by-click", .startBrief(GrantGateTests.brief()), doneBy: .user),
            started("goal-step", brief),
            started("other-step", .startBrief(GrantGateTests.brief(step: otherStep))),
            started("no-such-brief", brief, brief: 1),
            started("not-a-brief", .cleanUp(items: [])),
        ]
        let noGoal = GrantGateTests.grant(.controlOwnSessions)
        #expect(SupervisorService.ownSessions(of: noGoal, started: all, goals: goals) == ["by-grant", "goal-step", "other-step",
                                                                                         "no-such-brief", "not-a-brief"])
        let forGoal = GrantGateTests.grant(.controlOwnSessions, goal: goal)
        #expect(SupervisorService.ownSessions(of: forGoal, started: all, goals: goals) == ["goal-step"])
    }

    // MARK: What clients see

    @Test func onlyStartsUnderAGrantCarryTheChip() async throws {
        try await withGrantRig { rig in
            let (_, record) = try await GrantRaceTests().card(rig, .startBrief(rig.brief()))
            let origin = StartOrigin(proposal: record.proposal.id)
            #expect(await rig.service.startRefusal(origin, projectPath: rig.path) == nil)
            await rig.service.recordStart(origin, sessionId: "s-user", projectPath: rig.path)
            #expect(await rig.service.grantsState().sessions.isEmpty)
        }
    }

    @Test func theActivityNamesEveryKindOfRow() async throws {
        try await withGrantRig { rig in
            _ = try await T().ownSession(rig)
            let short = try await rig.give(.controlOwnSessions, hours: 1)
            _ = await rig.service.handle(.revokeGrants(id: short.id), client: nil)
            try await rig.give(T.messages, hours: 1)
            rig.clock.advance(by: 3_601)
            await rig.service.sweepGrants()
            let kinds = await rig.service.grantActivity().map(\.kind)
            #expect(Set(kinds) == [.given, .used, .revoked, .expired])
        }
    }

    // MARK: Claims

    @Test func aClaimForAMessageThatIsNotTheProposedOneIsRefused() async throws {
        try await withGrantRig { rig in
            let action = ThreadAction.replyToSession(sessionId: "s-own", text: "Carry on")
            let proposal = SupervisorProposal(id: UUID(), messageId: UUID(), action: action, state: .open)
            let record = ProposalStore.Record(proposal: proposal, thread: rig.path)
            #expect(await rig.service.claimGranted(record, grant: UUID()) == SupervisorService.unknownProposal)
        }
    }

    @Test func aClaimTheStoreCannotWriteLeavesTheCardStale() async throws {
        try await withGrantRig { rig in
            let (_, record) = try await GrantRaceTests().card(rig, .replyToSession(sessionId: "s-own", text: "Carry on"))
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_starts BEFORE INSERT ON supervisor_proposal_starts BEGIN SELECT RAISE(ABORT, 'full'); END")
            #expect(await rig.service.claimGranted(record, grant: UUID()) == HostErrorText.storeFailure)
            #expect(Self.logged(rig, "supervisor: cannot claim a card for a grant"))
            #expect(try rig.proposals.record(record.proposal.id)?.proposal.state == .stale)
        }
    }

    @Test func aClaimThatCannotBeGivenBackIsLoggedAndItsRecordIsStale() async throws {
        try await withGrantRig { rig in
            let (_, record) = try await GrantRaceTests().card(rig, .sessionControl(sessionId: "s-own", control: .interrupt, reason: "r"))
            #expect(await rig.service.claimGranted(record, grant: UUID()) == nil)
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER keep_starts BEFORE DELETE ON supervisor_proposal_starts BEGIN SELECT RAISE(ABORT, 'locked'); END")
            await rig.service.releaseGranted(record)
            #expect(Self.logged(rig, "supervisor: cannot give back a grant's claim"))
            #expect(try rig.proposals.record(record.proposal.id)?.proposal.state == .stale)
        }
    }

    // MARK: Ends

    @Test func whileGrantsAreOffNoGrantMayAct() async throws {
        try await withGrantRig(enabled: false) { rig in
            let grant = try rig.grantStore.give(
                #require(GrantDraft(scope: .controlOwnSessions, projectPath: rig.path, durationSeconds: 3_600)), id: UUID(),
                at: rig.clock.now)
            #expect(await !rig.service.grantMayAct(grant.id))
        }
    }

    @Test func aSweepTheStoreCannotReadIsLogged() async throws {
        try await withGrantRig { rig in
            try await rig.give(.controlOwnSessions)
            try Self.breakTable("supervisor_grants", in: rig.store)
            await rig.service.sweepGrants()
            #expect(Self.logged(rig, "supervisor: cannot sweep the grants"))
        }
    }

    // MARK: The executor

    @Test func withoutAnEngineEveryGrantRequestIsRefused() async {
        let refused: [ServerMessage] = [.error(GrantRequests.noEngine)]
        for requests in [GrantRequests.none, GrantRequests.engine { nil }] {
            #expect(await requests.send(.interrupt(sessionId: "s"), UUID()) == refused)
            #expect(await requests.interrupt("s") == refused)
        }
    }

    @Test func aProposalNoGrantCouldCoverStaysACard() async throws {
        try await withGrantRig { rig in
            try await rig.give(T.sessions)
            let proposal = SupervisorProposal(id: UUID(), messageId: UUID(), action: .cleanUp(items: []), state: .open)
            let record = ProposalStore.Record(proposal: proposal, thread: rig.path)
            #expect(await GrantExecutor.perform(record, in: rig.service) == .card(GrantExecutor.notGrantable))
            #expect(rig.sent.isEmpty)
        }
    }

    @Test func onlyAStartTakesAProjectAndOnlyAnErrorOrAFailureIsARefusal() {
        let interrupt = ClientMessage.interrupt(sessionId: "s")
        #expect(interrupt.started(in: "/projects/example") == interrupt)
        let failure = HostError(.refused, message: "not now")
        #expect(ServerMessage.failure(failure).refusalText == "not now")
        #expect(ServerMessage.error("no").refusalText == "no")
        #expect(ServerMessage.grants(GrantsState(enabled: true, live: [], sessions: [])).refusalText == nil)
    }
}
