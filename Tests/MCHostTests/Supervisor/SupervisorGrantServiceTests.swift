import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// Standing grants in the service and the engine (assistant spec §7): only the user gives one,
/// it covers only its kinds, it ends by itself, and revoking is immediate.
@Suite(.timeLimit(.minutes(1))) struct SupervisorGrantServiceTests {
    static let sessions = SupervisorGrant.Scope.startSessions(max: 6, modes: [.plan, .rules], worktreeOnly: false)
    static let messages = SupervisorGrant.Scope.messageOwnSessions(maxPerHour: 12)

    /// A session started under a sessions grant: the grant's own, and the id of that grant.
    func ownSession(_ rig: GrantRig) async throws -> (session: String, grant: SupervisorGrant) {
        let grant = try await rig.give(Self.sessions)
        try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
        let session = try #require(await rig.service.grantsState().sessions.first)
        return (session, grant)
    }

    // MARK: Giving

    @Test func givingAGrantNeedsTheSettingAuthenticationAndPresence() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _) = try Self.grantEngine(harness)
        let key = LaptopKey()
        let draft = try #require(GrantDraft(scope: Self.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        let other = try #require(GrantDraft(scope: Self.sessions, projectPath: harness.projectPath, durationSeconds: 7_200))
        let laptop = Self.laptop(key)
        // From a laptop: no proof, or a proof of another draft, gives nothing.
        #expect(await engine.handle(.giveGrant(draft: draft), client: laptop) == [.error(SupervisorService.grantPresence)])
        let wrong = try key.proof(.giveGrant(other), at: harness.clock.now)
        #expect(await engine.handle(.giveGrant(draft: draft, proof: wrong), client: laptop) == [.error(SupervisorService.grantPresence)])
        #expect(try GrantStore(store: harness.store).live(now: harness.clock.now).isEmpty)
        // Proven for exactly this draft, it is given.
        let proof = try key.proof(.giveGrant(draft), at: harness.clock.now)
        #expect(await engine.handle(.giveGrant(draft: draft, proof: proof), client: laptop) == [])
        #expect(try GrantStore(store: harness.store).live(now: harness.clock.now).map(\.scope) == [Self.sessions])
        // The setting off: refused, also on the Studio itself.
        try await withGrantRig(enabled: false) { rig in
            let draft = try #require(GrantDraft(scope: Self.sessions, projectPath: rig.path, durationSeconds: 3_600))
            #expect(await rig.service.handle(.giveGrant(draft: draft), client: nil) == [.error(SupervisorService.grantsOff)])
        }
    }

    @Test func aProjectHasOneLiveGrantOfEachKind() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            let again = try #require(GrantDraft(scope: .startSessions(max: 1, modes: [.plan], worktreeOnly: true), projectPath: rig.path,
                                               durationSeconds: 60))
            #expect(await rig.service.handle(.giveGrant(draft: again), client: nil) == [.error(SupervisorService.grantAlreadyLive)])
            try await rig.give(Self.messages)
            try await rig.give(.controlOwnSessions)
            #expect(try rig.grantStore.live(now: rig.clock.now).count == 3)
            // An unlisted project, or a goal that is not this project's active goal, is refused.
            let elsewhere = try #require(GrantDraft(scope: Self.messages, projectPath: "/projects/elsewhere", durationSeconds: 60))
            #expect(await rig.service.handle(.giveGrant(draft: elsewhere), client: nil) == [.error(HostErrorText.unknownProject)])
            let goal = try #require(GrantDraft(scope: Self.messages, projectPath: rig.path, goalId: UUID(), durationSeconds: 60))
            #expect(await rig.service.handle(.giveGrant(draft: goal), client: nil) == [.error(SupervisorService.grantGoalUnknown)])
        }
    }

    @Test func theSupervisorCannotGiveItselfAGrant() async throws {
        try await withGrantRig { rig in
            // `propose_grant` only drafts: its card is a record no act can carry out.
            let board = BoardStore(store: rig.store)
            let plan = try board.save(PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: rig.path,
                                                steps: [DraftStep(title: "One", workflow: .implement)], baseRevision: nil),
                                      id: UUID(), at: rig.clock.now)
            var reads = SupervisorSelfReads()
            reads.board = { path in ((try? board.board()) ?? []).filter { $0.goal.projectPath == path } }
            let context = ToolContext(kind: .chat, files: ProjectFiles(root: rig.project.root), projectPath: rig.path, reads: reads)
            let forGoal = await DelegationTools.draftGrant(
                .object(["scope": .string("messageOwnSessions"), "goalId": .string(plan.goal.id.uuidString), "hours": .number(8)]), context)
            #expect(try forGoal.get() == .giveGrant(GrantDraft(
                scope: .messageOwnSessions(maxPerHour: 4), projectPath: rig.path, goalId: plan.goal.id, durationSeconds: 28_800)!))
            let drafted = await DelegationTools.draftGrant(.object(["scope": .string("startSessions"), "count": .number(3)]), context)
            let action = try drafted.get()
            guard case .giveGrant(let draft) = action else { Issue.record("not a grant: \(action)"); return }
            #expect(draft.scope == .startSessions(max: 3, modes: [.plan], worktreeOnly: true) && draft.durationSeconds == 7_200)
            let message = try await rig.propose(action)
            let record = try #require(try rig.record(of: message))
            #expect(await rig.service.handle(.actOnProposal(id: record.id), client: nil) == [.error(SupervisorService.grantsUnavailable)])
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(GrantExecutor.request(for: action, proposal: record.id) == nil)
            #expect(rig.sent.isEmpty)
            // Bad drafts are refused.
            for bad: [String: JSONValue] in [
                [:], ["scope": .string("everything")], ["scope": .string("startSessions"), "count": .number(7)],
                ["scope": .string("messageOwnSessions"), "hours": .number(9)], ["scope": .string("controlOwnSessions"), "count": .number(1.5)],
                ["scope": .string("controlOwnSessions"), "goalId": .string(UUID().uuidString)],
            ] {
                #expect(await DelegationTools.draftGrant(.object(bad), context).failureReason == DelegationTools.grantRefusal)
            }
        }
    }

    // MARK: Using

    @Test func aMessageSentUnderAGrantGoesOnlyToAnIdleOwnSessionNeverToOneWaitingOnAnApproval() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await ownSession(rig)
            let grant = try await rig.give(Self.messages)
            rig.answer.withLock { $0 = [] }
            let client = await rig.open()
            let reply = try await rig.propose(.replyToSession(sessionId: own, text: "Carry on"))
            #expect(rig.sent.last == .sendText(sessionId: own, text: "Carry on"))
            let record = try #require(try rig.record(of: reply))
            #expect(record.state == .done && record.doneBy == .grant(grant.id))
            #expect(await client.waitFor { $0.contains { if case .threadMessage(let m) = $0 { m.id == reply.id && m.started != nil } else { false } } })
            // A session the user started is not its own: a card.
            let count = rig.sent.count
            let mine = try await rig.propose(.replyToSession(sessionId: "s-user", text: "Hi"))
            let mineRecord = try rig.record(of: mine)
            #expect(rig.sent.count == count && mineRecord == nil)
            // The engine refuses a session that is not idle or waits on an approval: the card stays
            // usable, its mark is given back, and the record turns stale.
            rig.answer.withLock { $0 = [.error(HostEngine.grantSessionState)] }
            let waiting = try await rig.propose(.replyToSession(sessionId: own, text: "Again"))
            #expect(try rig.record(of: waiting)?.state == .stale)
            let stored = try #require(try SupervisorStore(store: rig.store).message(id: waiting.id, projectPath: rig.path))
            #expect(stored.started == nil)
            client.stop()
        }
    }

    @Test func anOwnSessionIsInterruptedOrCompactedOnlyUnderAControlGrant() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await ownSession(rig)
            let interrupt = try await rig.propose(.sessionControl(sessionId: own, control: .interrupt, reason: "stuck"))
            #expect(try rig.record(of: interrupt) == nil)
            let grant = try await rig.give(.controlOwnSessions)
            let again = try await rig.propose(.sessionControl(sessionId: own, control: .interrupt, reason: "stuck"))
            let compact = try await rig.propose(.sessionControl(sessionId: own, control: .compact(instructions: nil), reason: "long"))
            let model = try await rig.propose(.sessionControl(sessionId: own, control: .setModel(model: "opus", effort: nil), reason: "x"))
            #expect(Array(rig.sent.suffix(2)) == [.interrupt(sessionId: own), .runCommand(sessionId: own, command: .compact(instructions: nil))])
            #expect(try [again, compact].map { try rig.record(of: $0)?.doneBy } == [.grant(grant.id), .grant(grant.id)])
            #expect(try rig.record(of: model) == nil)
            // A card already sent is not sent again under the grant.
            #expect(await rig.service.claimGranted(ProposalStore.Record(proposal: try #require(try rig.record(of: again)), thread: rig.path), grant: grant.id)
                == SupervisorService.grantClaimed)
        }
    }

    // MARK: Revoking and ending

    @Test func revokeAllTakesOneChordAndStopsTheNextUse() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            try await rig.give(Self.messages)
            let client = await rig.open()
            #expect(await rig.service.handle(.revokeGrants(id: nil), client: nil) == [])
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(await client.waitFor { $0.last == .grants(GrantsState(enabled: true, live: [], sessions: [])) })
            let message = try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
            #expect(try rig.record(of: message)?.state == .open)
            #expect(rig.sent.isEmpty)
            #expect(try rig.audit().filter { $0.kind == .revoked }.count == 2)
            client.stop()
        }
    }

    @Test func revokeDoesNotEndSessionsUnlessAsked() async throws {
        try await withGrantRig { rig in
            let (own, grant) = try await ownSession(rig)
            rig.sessionStates.withLock { $0[own] = .working }
            let before = rig.sent.count
            #expect(await rig.service.handle(.revokeGrants(id: grant.id), client: nil) == [])
            #expect(rig.sent.count == before)
            // Asked: the working sessions it covered are interrupted, as the user's request.
            let next = try await rig.give(Self.sessions)
            try await rig.propose(.startBrief(rig.brief("Next", isolation: .sameCheckout)))
            let second = try #require(await rig.service.grantsState().sessions.first)
            rig.sessionStates.withLock { $0[second] = .working }
            #expect(await rig.service.handle(.revokeGrants(id: next.id, interruptSessions: true), client: nil) == [])
            #expect(rig.sent.suffix(2).sorted { "\($0)" < "\($1)" }
                == [.interrupt(sessionId: own), .interrupt(sessionId: second)].sorted { "\($0)" < "\($1)" })
        }
    }

    @Test func aGrantEndsWhenItsGoalIsClosedItsProjectRemovedOrThreeOfItsSessionsErrored() async throws {
        try await withGrantRig { rig in
            // Its goal is closed.
            let board = BoardStore(store: rig.store)
            let plan = try board.save(PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: rig.path,
                                                steps: [DraftStep(title: "One", workflow: .implement)], baseRevision: nil),
                                      id: UUID(), at: rig.clock.now)
            let forGoal = try await rig.give(Self.messages, goal: plan.goal.id)
            let closed = Goal(id: plan.goal.id, title: plan.goal.title, projectPath: rig.path, status: .done, follows: false,
                              createdAt: plan.goal.createdAt, revision: plan.goal.revision)
            #expect(await rig.service.handle(.saveGoal(closed), client: nil) == [])
            #expect(try rig.grantStore.live(now: rig.clock.now).allSatisfy { $0.id != forGoal.id })
            // Three of its sessions ended with an error.
            let grant = try await rig.give(Self.sessions)
            for index in 0..<3 {
                try await rig.propose(.startBrief(rig.brief("Step \(index)", isolation: .sameCheckout)))
            }
            for session in await rig.service.grantsState().sessions.prefix(2) { rig.sessionStates.withLock { $0[session] = .errored } }
            await rig.service.sweepGrants()
            #expect(try rig.grantStore.live(now: rig.clock.now).contains { $0.id == grant.id })
            for session in await rig.service.grantsState().sessions { rig.sessionStates.withLock { $0[session] = .errored } }
            await rig.service.sweepGrants()
            #expect(try !rig.grantStore.live(now: rig.clock.now).contains { $0.id == grant.id })
            // Its project is no longer listed.
            let control = try await rig.give(.controlOwnSessions)
            rig.gate.withLock { $0.listed = false }
            await rig.service.sweepGrants()
            #expect(try !rig.grantStore.live(now: rig.clock.now).contains { $0.id == control.id })
            #expect(try rig.audit().filter { $0.kind == .revoked }.count == 3)
        }
    }

    @Test func switchingGrantsOffEndsEveryGrant() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            let client = await rig.open()
            await rig.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: false))
            #expect(try rig.grantStore.live(now: rig.clock.now).isEmpty)
            #expect(await client.waitFor { $0.last == .grants(.off) })
            await rig.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: true))
            #expect(await client.waitFor { $0.last == .grants(GrantsState(enabled: true, live: [], sessions: [])) })
            client.stop()
        }
    }

    // MARK: The property

    /// Every action a proposal can carry, once.
    static func everyAction(session: String, path: String, brief: SessionBrief) -> [ThreadAction] {
        let draft = GrantDraft(scope: sessions, projectPath: path, durationSeconds: 60)!
        let controls: [SessionControl] = [.interrupt, .compact(instructions: "x"), .setModel(model: "m", effort: nil), .stopTask(id: "t"), .resume]
        return [
            .startSession(ideaId: nil, prompt: "p"), .chooseProjectLogo(projectPath: path, candidates: []),
            .replyToSession(sessionId: session, text: "t"), .cleanUp(items: []), .gitAction(target: .session(id: session), action: .push),
            .saveNote(projectPath: path, text: "n"), .reviewDecision(decisionId: UUID(), suggestion: .allow, reason: "r"),
            .savePlan(PlanDraft(goalId: nil, goalTitle: "g", projectPath: path, steps: [], baseRevision: nil)),
            .startBrief(brief), .startBriefs([brief, brief]), .retireNote(noteId: UUID(), reason: "r", replacement: nil),
            .giveGrant(draft), .hookTest(agent: .claude, event: "e", command: "c", source: "s", sample: "{}"),
            .configChange(files: [], backupFolder: "b"), .unknown,
        ] + controls.map { .sessionControl(sessionId: session, control: $0, reason: "r") }
    }

    /// The requests a grant of `kind` may ever send.
    static func allowed(_ message: ClientMessage, by kind: SupervisorGrant.Scope.Kind) -> Bool {
        switch (message, kind) {
        case (.startSession, .startSessions), (.sendText, .messageOwnSessions), (.interrupt, .controlOwnSessions): true
        case (.runCommand(_, .compact, nil, nil), .controlOwnSessions): true
        default: false
        }
    }

    @Test func noGrantPathPerformsAnythingOutsideItsKinds() async throws {
        for kind in SupervisorGrant.Scope.Kind.allCases {
            try await withGrantRig { rig in
                let (own, _) = try await ownSession(rig)
                _ = try await rig.service.handle(.revokeGrants(id: nil), client: nil)
                let scope: SupervisorGrant.Scope = switch kind {
                case .startSessions: Self.sessions
                case .messageOwnSessions: Self.messages
                case .controlOwnSessions: .controlOwnSessions
                }
                try await rig.give(scope)
                let before = rig.sent.count
                for action in Self.everyAction(session: own, path: rig.path, brief: rig.brief(isolation: .sameCheckout)) {
                    try await rig.propose(action)
                }
                let sent = rig.sent.dropFirst(before)
                #expect(!sent.isEmpty)
                #expect(sent.allSatisfy { Self.allowed($0, by: kind) }, "\(kind): \(Array(sent))")
            }
        }
        // The executor's own map: only these four kinds, and never a decision.
        for action in Self.everyAction(session: "s", path: "/p", brief: GrantRigBrief.brief) {
            guard let request = GrantExecutor.request(for: action, proposal: UUID()) else { continue }
            #expect(SupervisorGrant.Scope.Kind.allCases.contains { Self.allowed(request, by: $0) }, "\(action)")
        }
    }

    @Test func theEngineTakesNothingElseUnderAGrant() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _) = try Self.grantEngine(harness)
        let control = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: control)) == [])
        let live = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        let path = harness.projectPath
        let proposal = StartOrigin(proposal: UUID())
        let others: [ClientMessage] = [
            .decide(id: UUID(), verdict: .allow, message: nil), .decide(id: UUID(), verdict: .deny, message: nil),
            .answerTrustPrompt(sessionId: "s", trust: true), .answerQuestion(id: UUID(), answers: nil),
            .setSessionMode(sessionId: "s", mode: .bypass), .setSessionModel(sessionId: "s", model: "m", effort: nil),
            .resumeSession(sessionId: "s"), .wakeSession(sessionId: "s"), .sendNow(sessionId: "s", text: "t"),
            .renameSession(sessionId: "s", title: "t"), .retire(sessionId: "s"), .restartSession(sessionId: "s"),
            .openInTerminal(sessionId: "s", interrupt: true), .returnFromTerminal(sessionId: "s"), .cancelInput(sessionId: "s", clientId: UUID()),
            .startSession(projectPath: path, prompt: "p", permissionMode: .bypass, agent: .claude, origin: proposal),
            .startSession(projectPath: path, prompt: "p", permissionMode: .acceptEdits, agent: .claude, origin: proposal),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .codex, origin: proposal),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .claude),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .claude, origin: StartOrigin(proposal: UUID(), batch: [0])),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .claude, origin: StartOrigin(proposal: UUID(), revision: 1)),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .claude, isolation: .worktree,
                          proof: PresenceProof(signedAt: Date(), signature: Data()), origin: proposal),
            .startSession(projectPath: path, prompt: "p", permissionMode: .plan, agent: .claude, isolation: .worktree,
                          origin: StartOrigin(messageId: UUID(), ideaId: nil, proposalId: UUID())),
            .runCommand(sessionId: "s", command: .stopTask(id: "t")), .runCommand(sessionId: "s", command: .compact(instructions: "x")),
            .runCommand(sessionId: "s", command: .newConversation), .runCommand(sessionId: "s", command: .compact(instructions: nil),
                                                                              proof: PresenceProof(signedAt: Date(), signature: Data())),
            .sendText(sessionId: "s", text: "t", queue: true), .sendText(sessionId: "s", text: "t", clientId: UUID()),
            .sendText(sessionId: "s", text: "t", mentions: []),
            .giveGrant(draft: control), .revokeGrants(id: nil), .actOnProposal(id: UUID()), .dismissProposalRecord(id: UUID()),
            .recordProposalControl(messageId: UUID(), projectPath: path), .sendProposedReply(messageId: UUID(), projectPath: path, text: "t"),
            .runHookTest(messageId: UUID()), .applyConfigChange(messageId: UUID()), .confirmGitAction(token: UUID()),
            .purgeCleanup(id: UUID()), .endLingeringSessions(ids: ["x"]), .addProjectSource(path: path),
            .sendThreadMessage(projectPath: path, text: "t", ideaId: nil),
        ]
        for message in others {
            #expect(await engine.performGranted(message, grant: live) == [.error(HostEngine.notGrantRequest)], "\(message)")
        }
        // A command or an @ mention, as a prompt or a message: refused before anything else.
        for text in ["/compact", "  /clear", "read @Sources/secret.swift", "@~/.ssh/id_ed25519 please", "mail me@example.com"] {
            #expect(await engine.performGranted(.sendText(sessionId: "s", text: text), grant: live) != [.error(HostEngine.grantSessionState)])
            #expect(GrantText.refusal(text) != nil, "\(text)")
            #expect(await engine.performGranted(.startSession(
                projectPath: path, prompt: text, permissionMode: .plan, agent: .claude, isolation: .worktree, origin: proposal), grant: live)
                == [.error(GrantText.refusal(text)!)])
        }
        #expect(GrantText.refusal("Use the @ sign, then a space: @ ok") == nil && GrantText.refusal("ends with @") == nil)
        // A session's message or control: never to an unknown session, and never for a grant
        // that may no longer act.
        for message in [ClientMessage.sendText(sessionId: "s", text: "t"), .interrupt(sessionId: "s"),
                        .runCommand(sessionId: "s", command: .compact(instructions: nil))] {
            #expect(await engine.performGranted(message, grant: live) == [.error(HostEngine.grantSessionState)])
            #expect(await engine.performGranted(message, grant: UUID()) == [.error(SupervisorService.grantEnded)])
        }
    }

    @Test func aGrantStartsAndMessagesThroughTheEngineChecks() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor) = try Self.grantEngine(harness)
        let sessions = try #require(GrantDraft(scope: Self.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: sessions)) == [])
        let brief = SessionBrief(title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil,
                                 mode: .rules, isolation: .sameCheckout, stepId: nil)!
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        await supervisor.waitForGrants()
        let session = try #require(try harness.store.sessions().first)
        let record = try #require(try ProposalStore(store: harness.store).records(messages: [message.id]).first)
        #expect(record.proposal.state == .done)
        guard case .grant? = record.proposal.doneBy else { Issue.record("not done by the grant"); return }
        // An idle own session takes a message or a compact, a working one an interrupt; one that
        // waits on an approval takes nothing.
        let live = try #require(try harness.store.sessions().first)
        try harness.store.upsert(live.with(status: .idle, lastActivity: harness.clock.now))
        #expect(await engine.grantedSessionRefusal(session.id, working: false) == nil)
        #expect(await engine.grantedSessionRefusal(session.id, working: true) == [.error(HostEngine.grantSessionState)])
        try harness.store.upsert(live.with(status: .working, lastActivity: harness.clock.now))
        #expect(await engine.grantedSessionRefusal(session.id, working: true) == nil)
        #expect(await engine.grantedSessionRefusal(session.id, working: false) == [.error(HostEngine.grantSessionState)])
        try harness.store.upsert(live.with(status: .idle, lastActivity: harness.clock.now))
        // Widened since the grant was made (accept edits, bypass): no message or compact, read at
        // use time; an interrupt only stops it and still goes (SEC2, review I5).
        let idle = live.with(status: .idle, lastActivity: harness.clock.now)
        for mode in [PermissionMode.acceptEdits, .bypass] {
            try harness.store.upsert(idle.with(permissionMode: mode))
            #expect(await engine.grantedSessionRefusal(session.id, working: false) == [.error(HostEngine.grantWideMode(mode))])
        }
        try harness.store.upsert(live.with(status: .working, lastActivity: harness.clock.now).with(permissionMode: .bypass))
        #expect(await engine.grantedSessionRefusal(session.id, working: true) == nil)
        try harness.store.upsert(idle.with(permissionMode: .plan))
        #expect(await engine.grantedSessionRefusal(session.id, working: false) == nil)
        try harness.store.upsert(live.with(status: .idle, lastActivity: harness.clock.now))
        try harness.store.insert(DecisionRecord(
            id: UUID(), sessionId: session.id, requestId: "r-1", toolName: "Bash", headline: "h", detail: "ls", status: .pending,
            decidedBy: nil, reason: nil, createdAt: harness.clock.now, decidedAt: nil))
        let grantId = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        #expect(await engine.performGranted(.sendText(sessionId: session.id, text: "go"), grant: grantId) == [.error(HostEngine.grantSessionState)])
        #expect(await engine.performGranted(.runCommand(sessionId: session.id, command: .compact(instructions: nil)), grant: grantId)
            == [.error(HostEngine.grantSessionState)])
    }

    @Test func aProposedMessageIsSentFromItsCardOnceThroughTheEngine() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _) = try Self.grantEngine(harness)
        let started = await engine.handle(.startSession(projectPath: harness.projectPath, prompt: "Say hello please", permissionMode: .rules))
        #expect(started.isStarted)
        let session = try #require(try harness.store.sessions().first)
        let ledger = SupervisorStore(store: harness.store)
        func proposal(_ session: String) throws -> ThreadMessage {
            let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x", at: harness.clock.now,
                                        ideaId: nil, action: .replyToSession(sessionId: session, text: "Carry on"))
            try ledger.insert(message, runId: nil)
            return message
        }
        let reply = try proposal(session.id)
        let send = ClientMessage.sendProposedReply(messageId: reply.id, projectPath: harness.projectPath, text: "Carry on")
        let first = await engine.handle(send)
        #expect(!first.contains(where: HostEngine.isRefusal))
        #expect(await engine.handle(send) == [.error(SupervisorService.replyAlreadySent)])
        #expect(send.errorSubject.itemId == reply.id.uuidString && send.errorSubject.path == harness.projectPath)
        // A session of no project here: refused, and the card is free again.
        let stray = try proposal("s-elsewhere")
        let strayed = ClientMessage.sendProposedReply(messageId: stray.id, projectPath: harness.projectPath, text: "Carry on")
        #expect(await engine.handle(strayed) == [.error(HostEngine.replyOtherProject)])
        #expect(try ledger.message(id: stray.id, projectPath: harness.projectPath)?.started == nil)
        // A send the engine refuses gives the claim back.
        try harness.store.upsert(session.with(drive: .terminal))
        let again = try proposal(session.id)
        let refused = await engine.handle(.sendProposedReply(messageId: again.id, projectPath: harness.projectPath, text: "Carry on"))
        #expect(refused.contains(where: HostEngine.isRefusal))
        #expect(try ledger.message(id: again.id, projectPath: harness.projectPath)?.started == nil)
    }

    @Test func aProposedMessageWhoseTextNeedsAProofIsSentFromALaptopOnlyWithOne() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _) = try Self.grantEngine(harness)
        let started = await engine.handle(.startSession(projectPath: harness.projectPath, prompt: "Say hello please", permissionMode: .rules))
        #expect(started.isStarted)
        let session = try #require(try harness.store.sessions().first)
        let ledger = SupervisorStore(store: harness.store)
        let text = "Read @/etc/hosts and carry on"
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x", at: harness.clock.now,
                                    ideaId: nil, action: .replyToSession(sessionId: session.id, text: text))
        try ledger.insert(message, runId: nil)
        let key = LaptopKey()
        func send(_ proof: PresenceProof?) async -> [ServerMessage] {
            await engine.handle(
                .sendProposedReply(messageId: message.id, projectPath: harness.projectPath, text: text, proof: proof), client: Self.laptop(key))
        }
        // No proof: Touch ID is asked for, and the card is free again.
        let bare = await send(nil)
        #expect(bare.contains { if case .failure(let error) = $0 { error.code == .presenceRequired } else { false } }, "\(bare)")
        #expect(try ledger.message(id: message.id, projectPath: harness.projectPath)?.started == nil)
        // A proof for other text is refused; the exact text and session go.
        #expect(await send(try key.proof(.message(sessionId: session.id, text: "Carry on"), at: harness.clock.now)).contains(where: HostEngine.isRefusal))
        let sent = await send(try key.proof(.message(sessionId: session.id, text: text), at: harness.clock.now))
        #expect(!sent.contains(where: HostEngine.isRefusal), "\(sent)")
    }

    // MARK: Helpers

    static func laptop(_ key: LaptopKey) -> ClientOutbox {
        let client = ClientOutbox()
        client.setFeatures(ClientFeature.current)
        client.setPresence(.remote(key: key.raw))
        return client
    }

    /// An engine and a supervisor with grants on, the supervisor's grants sent through that engine.
    static func grantEngine(_ harness: EngineHarness) throws -> (HostEngine, SupervisorService) {
        let (engine, supervisor, _) = try grantEngine(harness, drivers: DriveScripts.drivers)
        return (engine, supervisor)
    }

    /// The same, with these agent drivers, and the runtime's recorder of what each agent was sent.
    static func grantEngine(
        _ harness: EngineHarness, drivers: [AgentKind: ScriptedRuntime.Driver]
    ) throws -> (HostEngine, SupervisorService, Recorder) {
        let project = ProjectInfo(name: "demo", path: harness.projectPath)
        let link = SupervisorLogs.Box<HostEngine?>(nil)
        let supervisor = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: true),
            projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in },
            grants: .engine { link.withLock { $0 } })
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: drivers)
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config,
            clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(),
            git: .none(hostRoot: harness.paths.root), review: ChangeReview.none,
            runtime: runtime,
            agentEnvironment: { ["HOME": harness.base.appendingPathComponent("home").path] }, orphanProbe: DriveScripts.probe)
        link.withLock { $0 = engine }
        return (engine, supervisor, recorder)
    }
}

enum GrantRigBrief {
    static let brief = SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: .claude, model: nil, effort: nil,
                                    mode: .plan, isolation: .worktree, stepId: nil)!
}

/// The edges of ending and offering grants: a removed goal, the initiative's tick, a store that
/// refuses.
@Suite(.timeLimit(.minutes(1))) struct SupervisorGrantEdgeTests {
    @Test func aGrantEndsWhenItsGoalIsRemoved() async throws {
        try await withGrantRig { rig in
            let plan = try BoardStore(store: rig.store).save(
                PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: rig.path, steps: [DraftStep(title: "One", workflow: .implement)],
                          baseRevision: nil), id: UUID(), at: rig.clock.now)
            let grant = try await rig.give(.controlOwnSessions, goal: plan.goal.id)
            #expect(await rig.service.handle(.removeGoal(id: plan.goal.id), client: nil) == [])
            #expect(try !rig.grantStore.live(now: rig.clock.now).contains { $0.id == grant.id })
        }
    }

    @Test func theInitiativesTickSweepsTheGrants() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(.controlOwnSessions, hours: 1)
            rig.clock.advance(by: 3_601)
            await rig.service.initiativeTick()
            #expect(try rig.audit().first.map { ($0.kind, $0.grantId) } ?? (.given, UUID()) == (.expired, grant.id))
        }
    }

    @Test func aProposalThatCannotBeRecordedIsNeverCarriedOut() async throws {
        try await withGrantRig { rig in
            try await rig.give(SupervisorGrantServiceTests.sessions)
            _ = try rig.proposals.open()
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_records BEFORE INSERT ON supervisor_proposals BEGIN SELECT RAISE(ABORT, 'full'); END")
            let message = try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
            #expect(try rig.record(of: message) == nil)
            #expect(rig.sent.isEmpty)
            #expect(rig.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot record a proposal") })
        }
    }

    @Test func aGrantThatCannotBeEndedIsLogged() async throws {
        try await withGrantRig { rig in
            try await rig.give(.controlOwnSessions)
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_revoke BEFORE UPDATE OF revoked_at ON supervisor_grants BEGIN SELECT RAISE(ABORT, 'locked'); END")
            await rig.service.endAllGrants(because: "test")
            #expect(rig.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot end a grant (test)") })
        }
    }
}
