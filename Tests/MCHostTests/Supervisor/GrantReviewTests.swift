import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The A16 security review's findings: revocation after the use is counted, the exact requests
/// each kind may send, the text rules, ends that cannot be undone, and what the activity says.
@Suite(.timeLimit(.minutes(1))) struct GrantReviewTests {
    typealias T = SupervisorGrantServiceTests

    // MARK: I2: a revoke after the use is counted still stops the act

    @Test func aRevokeAfterTheUseIsCountedStopsAStart() async throws {
        try await withGrantRig { rig in
            try await rig.give(T.sessions)
            let service = rig.service
            rig.during.withLock { $0 = { _ in _ = await service.handle(.revokeGrants(id: nil), client: nil) } }
            let message = try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
            let record = try #require(try rig.record(of: message))
            #expect(record.state == .open && record.doneBy == nil)
            #expect(await rig.service.grantsState().sessions.isEmpty)
            // The use was counted and audited, then given nothing; the card is the user's again.
            #expect(try rig.audit().contains { $0.kind == .used })
            #expect(await rig.service.startRefusal(StartOrigin(proposal: record.id), projectPath: rig.path) == nil)
        }
    }

    @Test func aRevokeAfterTheUseIsCountedStopsAMessageAndAControl() async throws {
        for action in ["message", "control"] {
            try await withGrantRig { rig in
                let (own, _) = try await T().ownSession(rig)
                try await rig.give(action == "message" ? T.messages : .controlOwnSessions)
                let service = rig.service
                rig.during.withLock { $0 = { _ in _ = await service.handle(.revokeGrants(id: nil), client: nil) } }
                let proposed: ThreadAction = action == "message"
                    ? .replyToSession(sessionId: own, text: "Carry on") : .sessionControl(sessionId: own, control: .interrupt, reason: "r")
                let message = try await rig.propose(proposed)
                #expect(try rig.record(of: message)?.state == .stale, "\(action)")
                #expect(try SupervisorStore(store: rig.store).message(id: message.id, projectPath: rig.path)?.started == nil)
                #expect(await !rig.service.grantMayAct(UUID()))
            }
        }
    }

    @Test func aSessionLaunchedAsItsGrantIsRevokedWithItsSessionsIsInterrupted() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(T.sessions)
            let service = rig.service
            rig.afterClaim.withLock { $0 = { _ = await service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil) } }
            let message = try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
            #expect(try rig.record(of: message)?.doneBy == .grant(grant.id))
            #expect(rig.sent.last == .interrupt(sessionId: "s-grant-1"))
            #expect(rig.logs.withLock { $0 }.contains { $0.contains("interrupting it") })
        }
    }

    @Test func aGrantsStartIsNotLaunchedOnceItsGrantMayNotAct() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _) = try T.grantEngine(harness)
        let draft = try #require(GrantDraft(scope: T.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: draft)) == [])
        let grant = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        func start(_ grant: UUID?) -> HostEngine.NewSession {
            HostEngine.NewSession(projectPath: harness.projectPath, prompt: "p", mode: .plan, agent: .claude, model: nil, effort: nil,
                                  isolation: .sameCheckout, origin: nil, title: nil, grant: grant)
        }
        #expect(await engine.grantStartMayLaunch(start(nil)))
        #expect(await engine.grantStartMayLaunch(start(grant)))
        _ = await engine.handle(.revokeGrants(id: grant))
        #expect(await !engine.grantStartMayLaunch(start(grant)))
    }

    /// A grant's first prompt is sent only marked as the Supervisor's: a mark the store cannot
    /// keep ends the start before any agent is launched.
    @Test func aGrantsStartWhoseMarkCannotBeKeptIsNeverLaunched() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _, agents) = try T.grantEngine(harness, drivers: DriveScripts.drivers)
        let draft = try #require(GrantDraft(scope: T.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: draft)) == [])
        let grant = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        try harness.store.rawDatabase.execute("DROP TABLE IF EXISTS timeline_authors")
        try harness.store.rawDatabase.execute("CREATE TABLE timeline_authors (x TEXT)")
        let reply = await engine.startSession(HostEngine.NewSession(
            projectPath: harness.projectPath, prompt: "Add the missing test", mode: .plan, agent: .claude, model: nil, effort: nil,
            isolation: .sameCheckout, origin: nil, title: nil, grant: grant))
        guard case .error(let text)? = reply.first, reply.count == 1 else {
            Issue.record("the start was not refused: \(reply)")
            return
        }
        #expect(text.hasPrefix(HostEngine.startFailed))
        #expect(agents.specs.isEmpty && agents.transports.isEmpty)
    }

    // MARK: I1, Minor 7: exactly these requests, per kind

    /// The request each action is under a grant, written out for every case.
    static func expected(_ action: ThreadAction, proposal: UUID) -> ClientMessage? {
        switch action {
        case .startBrief(let brief):
            guard brief.agent == .claude, brief.mode == .plan || brief.mode == .rules else { return nil }
            return .startSession(projectPath: "", prompt: brief.prompt, permissionMode: brief.mode, agent: .claude, model: brief.model,
                                 effort: brief.effort, isolation: brief.isolation, origin: StartOrigin(proposal: proposal), title: brief.title)
        case .replyToSession(let session, let text): return .sendText(sessionId: session, text: text)
        case .sessionControl(let session, let control, _):
            switch control {
            case .interrupt: return .interrupt(sessionId: session)
            case .compact(nil): return .runCommand(sessionId: session, command: .compact(instructions: nil))
            case .compact, .setModel, .stopTask, .resume: return nil
            }
        case .startSession, .chooseProjectLogo, .cleanUp, .gitAction, .saveNote, .reviewDecision, .savePlan, .startBriefs, .retireNote,
             .giveGrant, .hookTest, .configChange, .unknown:
            return nil
        }
    }

    @Test func eachActionIsExactlyItsOneRequestOrNone() {
        let proposal = UUID()
        let actions = T.everyAction(session: "s", path: "/p", brief: GrantRigBrief.brief) + [
            .sessionControl(sessionId: "s", control: .compact(instructions: nil), reason: "r"),
            .startBrief(SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: .codex, model: nil, effort: nil, mode: .plan,
                                     isolation: .worktree, stepId: nil)!),
            .startBrief(SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: nil, model: nil, effort: nil, mode: .rules,
                                     isolation: .sameCheckout, stepId: nil)!),
        ]
        for action in actions {
            #expect(GrantExecutor.request(for: action, proposal: proposal) == Self.expected(action, proposal: proposal), "\(action)")
        }
    }

    @Test func eachKindSendsExactlyItsRequests() async throws {
        for kind in SupervisorGrant.Scope.Kind.allCases {
            try await withGrantRig { rig in
                let (own, _) = try await T().ownSession(rig)
                _ = await rig.service.handle(.revokeGrants(id: nil), client: nil)
                try await rig.give(kind == .startSessions ? T.sessions : kind == .messageOwnSessions ? T.messages : .controlOwnSessions)
                let before = rig.sent.count
                let brief = rig.brief(mode: .rules, isolation: .sameCheckout)
                let actions = T.everyAction(session: own, path: rig.path, brief: brief)
                    + [.sessionControl(sessionId: own, control: .compact(instructions: nil), reason: "r"),
                       .replyToSession(sessionId: own, text: "read @Sources/x.swift"), .replyToSession(sessionId: own, text: "/clear")]
                var proposals: [UUID] = []
                for action in actions {
                    let message = try await rig.propose(action)
                    if case .startBrief = action { proposals.append(try #require(try rig.record(of: message)).id) }
                }
                let sent = Array(rig.sent.dropFirst(before))
                let wanted: [ClientMessage] = switch kind {
                case .startSessions:
                    [.startSession(projectPath: rig.path, prompt: brief.prompt, permissionMode: .rules, agent: .claude,
                                   isolation: .sameCheckout, origin: StartOrigin(proposal: proposals[0]), title: brief.title)]
                case .messageOwnSessions: [.sendText(sessionId: own, text: "t")]
                case .controlOwnSessions: [.interrupt(sessionId: own), .runCommand(sessionId: own, command: .compact(instructions: nil))]
                }
                #expect(sent == wanted, "\(kind)")
            }
        }
    }

    // MARK: Minors 2, 3, 4: ends that stay ended

    @Test func whileTheSwitchIsOffEveryStoredGrantEndsAndNoneComesBack() async throws {
        try await withGrantRig(enabled: false) { rig in
            let draft = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: rig.path, durationSeconds: 3_600))
            let stored = try rig.grantStore.give(draft, id: UUID(), at: rig.clock.now)
            await rig.service.sweepGrants()
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            let again = try rig.grantStore.give(
                GrantDraft(scope: T.messages, projectPath: rig.path, durationSeconds: 3_600)!, id: UUID(), at: rig.clock.now)
            await rig.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: true))
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(Set(try rig.audit().filter { $0.kind == .revoked }.map(\.grantId)) == [stored.id, again.id])
        }
    }

    @Test func anExpiredGrantStaysEndedWhenTheClockGoesBack() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(.controlOwnSessions, hours: 1)
            rig.clock.advance(by: 3_600)
            await rig.service.sweepGrants()
            rig.clock.advance(by: -1_800)
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(await !rig.service.grantMayAct(grant.id))
            #expect(throws: GrantStore.Failure.notLive) {
                try rig.grantStore.recordUse(grant.id, proposalId: UUID(), action: .cleanUp(items: []), at: rig.clock.now)
            }
        }
    }

    @Test func erroredSessionsCountEvenOnceTheyAreGone() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(T.sessions)
            for index in 0..<3 {
                try await rig.propose(.startBrief(rig.brief("Step \(index)", isolation: .sameCheckout)))
            }
            let sessions = await rig.service.grantsState().sessions
            for session in sessions.prefix(2) { rig.sessionStates.withLock { $0[session] = .errored } }
            await rig.service.sweepGrants()
            // Those two are removed from the Studio's list; the third errs later.
            for session in sessions.prefix(2) { rig.sessionStates.withLock { $0[session] = nil } }
            rig.sessionStates.withLock { $0[sessions[2]] = .errored }
            await rig.service.sweepGrants()
            #expect(try !rig.grantStore.live(now: rig.clock.now).contains { $0.id == grant.id })
            #expect(try rig.grantStore.erroredCount(grant.id) == 3)
        }
    }

    @Test func aStoreThatCannotBeReadEndsNothingAndSaysSo() async throws {
        try await withGrantRig { rig in
            try await rig.give(.controlOwnSessions)
            try rig.store.rawDatabase.execute("ALTER TABLE supervisor_grants RENAME TO kept_grants")
            try rig.store.rawDatabase.execute("CREATE VIEW supervisor_grants AS SELECT 1 AS id")
            await rig.service.endAllGrants(because: "test")
            await rig.service.endGrants(ofGoal: UUID())
            #expect(await !rig.service.grantMayAct(UUID()))
            let logs = rig.logs.withLock { $0 }
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot read the grants to end them (test)") })
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot read the grants to end them (its goal was closed)") })
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot read the grants to check one") })
        }
    }

    // MARK: Minor 9: what each use did

    @Test func theActivitySaysWhatEachUseDidAndNamesItsCard() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            try await rig.give(T.messages)
            try await rig.give(.controlOwnSessions)
            try await rig.propose(.replyToSession(sessionId: own, text: "Carry on"))
            try await rig.propose(.sessionControl(sessionId: own, control: .interrupt, reason: "r"))
            try await rig.propose(.sessionControl(sessionId: own, control: .compact(instructions: nil), reason: "r"))
            rig.answer.withLock { $0 = [.error("no")] }
            let refused = try await rig.propose(.replyToSession(sessionId: own, text: "Again"))
            let used = await rig.service.grantActivity().filter { $0.kind == .used }
            #expect(used.map(\.outcome) == [.refused, .compacted, .interrupted, .sent, .started])
            #expect(used.first?.messageId == refused.id)
            #expect(SupervisorService.outcome(of: SupervisorProposal(id: UUID(), messageId: UUID(), action: .cleanUp(items: []), state: .done))
                == .unknown)
            let state = await rig.service.grantsState()
            #expect(state.starts.map(\.sessionId) == state.sessions && state.starts.count == 1)
        }
    }

    // MARK: Minor 6: an older client's raw send of a granted message

    @Test func aRawSendOfWhatAGrantJustSentIsRefused() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor) = try T.grantEngine(harness)
        supervisor.grantedReplies.note(sessionId: "s-1", text: "Carry on", at: harness.clock.now)
        let client = ClientOutbox()
        #expect(await engine.handle(.sendText(sessionId: "s-1", text: "Carry on"), client: client)
            == [.error(SupervisorService.replyAlreadySent)])
        #expect(await engine.handle(.sendText(sessionId: "s-1", text: "Something else"), client: client)
            != [.error(SupervisorService.replyAlreadySent)])
        let replies = GrantedReplies()
        let t0 = Date(timeIntervalSince1970: 1_000)
        replies.note(sessionId: "s", text: "t", at: t0)
        #expect(replies.sentRecently(sessionId: "s", text: "t", now: t0.addingTimeInterval(GrantedReplies.window - 1)))
        #expect(!replies.sentRecently(sessionId: "s", text: "t", now: t0.addingTimeInterval(GrantedReplies.window)))
        #expect(replies.sentRecently(sessionId: "s", text: "t", now: t0.addingTimeInterval(-60)))
        for index in 0..<GrantedReplies.maxKept { replies.note(sessionId: "x\(index)", text: "t", at: t0) }
        #expect(!replies.sentRecently(sessionId: "s", text: "t", now: t0))
    }

    @Test func aGrantedMessageIsRememberedForOlderClients() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await T().ownSession(rig)
            try await rig.give(T.messages)
            try await rig.propose(.replyToSession(sessionId: own, text: "Carry on"))
            #expect(rig.service.grantedReplies.sentRecently(sessionId: own, text: "Carry on", now: rig.clock.now))
        }
    }
}
