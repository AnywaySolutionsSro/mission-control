import Foundation
import Synchronization
import MCProtocol
import Testing
@testable import MCHost

/// A6 round 2: a brief the user edits on the start sheet is checked and stored as a revision,
/// then started as that revision with a proof of its content; a batch is proven once, for the
/// ordered list of its ticked briefs.
@Suite(.timeLimit(.minutes(1))) struct BriefRevisionTests {
    typealias Tests = SupervisorProposalServiceTests

    func laptop(_ key: LaptopKey) -> ClientOutbox {
        let client = ClientOutbox()
        client.setFeatures(ClientFeature.current)
        client.setPresence(.remote(key: key.raw))
        return client
    }

    func brief(_ prompt: String, step: UUID?, mode: PermissionMode = .rules, workflow: DelegationWorkflow = .implement,
               model: String? = nil, effort: String? = nil) -> SessionBrief {
        SessionBrief(title: "One", prompt: prompt, workflow: workflow, agent: .claude, model: model, effort: effort, mode: mode,
                     isolation: .sameCheckout, stepId: step)!
    }

    @Test func anEditedBriefIsCheckedStoredAndStartedAsThatRevision() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let stored = try #require(try supervisor.storedBrief(id, index: 0))
        let revised = brief("Do it, with tests", step: stored.stepId)
        // What an edit may not change, and what it may not name.
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("x", step: nil)), client: nil)
            == [.error(SupervisorService.revisionKeepsStep)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("x", step: stored.stepId, workflow: .plan)), client: nil)
            == [.error(SupervisorService.revisionKeepsStep)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("x", step: stored.stepId, effort: "high")), client: nil)
            == [.error(SupervisorService.revisionKeepsAgent)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("x", step: stored.stepId, model: "opus")), client: nil)
            == [.error(SupervisorService.revisionKeepsAgent)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 3, revised: revised), client: nil)
            == [.error(SupervisorService.unknownProposal)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: UUID(), brief: 0, revised: revised), client: nil)
            == [.error(SupervisorService.unknownProposal)])
        // A good edit is stored as revision 1 and answered with its draft.
        let draft = await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: revised), client: nil)
        let next = StartOrigin(proposal: id, brief: 0, revision: 1)
        #expect(draft == [.newSessionDraft(projectPath: harness.projectPath, prompt: revised.prompt, brief: revised, origin: next)])
        #expect(try supervisor.storedBrief(id, index: 0, revision: 1) == revised)
        #expect(try supervisor.storedBrief(id, index: 0, revision: 2) == nil)
        // The start must carry the revision, and from a laptop a proof of its content.
        let key = LaptopKey()
        let client = laptop(key)
        func start(_ prompt: String, _ proof: PresenceProof?) async -> [ServerMessage] {
            await engine.handle(.startSession(projectPath: harness.projectPath, prompt: prompt, permissionMode: .rules, proof: proof, origin: next), client: client)
        }
        let oldProof = try key.proof(.startBrief(proposalId: id, brief: 0, content: stored), at: harness.clock.now)
        #expect(await start(revised.prompt, oldProof) == [.error(PresenceGate.Refusal.invalid.message)])
        let proof = try key.proof(.startBrief(proposalId: id, brief: 0, content: revised), at: harness.clock.now)
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: stored.prompt, origin: next))
            == [.error(SupervisorService.briefChanged)])
        #expect(await start(revised.prompt, proof).isStarted)
        #expect(try harness.store.sessions().count == 1)
        // Once started (the record is done), the brief is not edited again.
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: revised), client: nil)
            == [.error(SupervisorService.proposalDone)])
    }

    @Test func anEditIsAsStrictAsAProposedBrief() {
        let original = brief("Do it", step: nil)
        func refusal(_ revised: SessionBrief, of base: SessionBrief? = nil) -> String? {
            SupervisorService.revisionRefusal(of: base ?? original, revised)
        }
        func titled(_ title: String) -> SessionBrief {
            SessionBrief(title: title, prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .rules,
                         isolation: .sameCheckout, stepId: nil)!
        }
        // Hidden or unclean text in the prompt or the title; a leading command or mark; spaces around.
        for prompt in ["Do it\u{FE0F}", "Do \u{202E}it", "Do it\u{E0041}", "  Do it", "Do it\n"] {
            #expect(refusal(brief(prompt, step: nil)) == SupervisorService.revisionHidden, "\(prompt.unicodeScalars.map(\.value))")
        }
        #expect(refusal(brief("/superpowers:brainstorming Do it", step: nil)) == SessionBriefCheck.leadingCommand)
        #expect(refusal(brief("\u{301}Do it", step: nil)) == SessionBriefCheck.leadingMark)
        #expect(refusal(titled("One\u{200B}")) == SupervisorService.revisionHidden)
        #expect(refusal(titled("One\ntwo")) == SupervisorService.revisionHidden)
        // Agent, model and effort are pinned.
        let codex = SessionBrief(title: "One", prompt: "Do it", workflow: .implement, agent: .codex, model: nil, effort: nil,
                                 mode: .rules, isolation: .sameCheckout, stepId: nil)!
        #expect(refusal(codex) == SupervisorService.revisionKeepsAgent)
        // A prompt that opened with the workflow's command keeps it, then follows the same rules.
        let command = brief("/superpowers:test-driven-development Build it", step: nil)
        #expect(refusal(brief("/superpowers:test-driven-development Build it with tests", step: nil), of: command) == nil)
        #expect(refusal(brief("Build it", step: nil), of: command) == SupervisorService.revisionKeepsOpening)
        #expect(refusal(brief("/superpowers:test-driven-development /other", step: nil), of: command) == SessionBriefCheck.leadingCommand)
        #expect(refusal(brief("/superpowers:test-driven-development ", step: nil), of: command) == SessionBriefCheck.noPrompt)
        #expect(refusal(titled("One\u{FE0F}")) == SupervisorService.revisionHidden)
        #expect(refusal(brief("Do it, carefully", step: nil)) == nil)
    }

    @Test func aBriefIsRevisedAtMostSixteenTimes() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let step = try #require(try supervisor.storedBrief(id, index: 0)).stepId
        for n in 1...BoardLimits.revisions {
            guard case .newSessionDraft(_, _, _, let made?)? = await supervisor.handle(
                .reviseBrief(proposalId: id, brief: 0, revised: brief("Take \(n)", step: step)), client: nil).first else {
                Issue.record("revision \(n) not stored")
                return
            }
            #expect(made.revision == n)
        }
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("Again", step: step)), client: nil)
            == [.error(SupervisorService.tooManyRevisions)])
        // Settling the record deletes its revisions; the store keeps at most `maxRevisions` in all.
        let store = ProposalStore(store: harness.store)
        _ = try store.settle(id, to: .dismissed, doneBy: nil, at: harness.clock.now)
        #expect(try store.revision(id, brief: 0, 1) == nil)
        // At the overall cap the oldest revisions of other records make room: editing never stops.
        let oldest = UUID()
        _ = try store.addRevision(oldest, brief: 0, brief("x", step: nil), at: harness.clock.now)
        for n in 1..<ProposalStore.maxRevisions {
            _ = try store.addRevision(UUID(), brief: n % 4, brief("x", step: nil), at: harness.clock.now.addingTimeInterval(Double(n)))
        }
        let latest = UUID()
        #expect(try store.addRevision(latest, brief: 0, brief("x", step: nil), at: harness.clock.now.addingTimeInterval(2_000)) == 1)
        #expect(try store.revision(oldest, brief: 0, 1) == nil && store.revision(latest, brief: 0, 1) != nil)
        let kept = try harness.store.rawDatabase.query("SELECT count(*) FROM supervisor_brief_revisions") { Int($0.int(0)) }.first
        #expect(kept == ProposalStore.maxRevisions)
        // A week later the revisions of records left open are pruned by the next edit.
        let later = harness.clock.now.addingTimeInterval(ProposalStore.maxRevisionAge + 3_000)
        #expect(try store.addRevision(UUID(), brief: 0, brief("x", step: nil), at: later) == 1)
        #expect(try store.revision(latest, brief: 0, 1) == nil)
        #expect(SupervisorService.revisionRefusal(of: brief("a", step: step), brief("b", step: step)) == nil)
    }

    /// The audit's scenario (Z3 I6): revision 1 on day 0, revision 2 on day 3, an edit on day 8.
    /// The next number is the highest kept plus one, and a brief's revisions are pruned together
    /// (by the age of its newest), so a number is never stored twice.
    @Test func revisionNumbersNeverCollideAfterAPrune() throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let store = ProposalStore(store: harness.store)
        let id = UUID()
        let day: TimeInterval = 24 * 3_600
        let start = harness.clock.now
        #expect(try store.addRevision(id, brief: 0, brief("one", step: nil), at: start) == 1)
        #expect(try store.addRevision(id, brief: 0, brief("two", step: nil), at: start.addingTimeInterval(3 * day)) == 2)
        #expect(try store.addRevision(id, brief: 0, brief("three", step: nil), at: start.addingTimeInterval(8 * day)) == 3)
        // Revision 1 is past the age, but its brief's newest is not: the brief keeps all three.
        #expect(try store.revision(id, brief: 0, 1)?.prompt == "one")
        #expect(try store.revision(id, brief: 0, 3)?.prompt == "three")
        // Rows already cut by an older prune (only revision 2 left): the next is 3, not 2.
        let other = UUID()
        _ = try store.addRevision(other, brief: 1, brief("a", step: nil), at: start)
        _ = try store.addRevision(other, brief: 1, brief("b", step: nil), at: start)
        try harness.store.rawDatabase.execute(
            "DELETE FROM supervisor_brief_revisions WHERE proposal_id = ? AND revision = 1", [.text(other.uuidString)])
        #expect(try store.addRevision(other, brief: 1, brief("c", step: nil), at: start) == 3)
        #expect(try store.revision(other, brief: 1, 2)?.prompt == "b")
        // A brief whose newest revision is past the age goes whole.
        let later = start.addingTimeInterval(8 * day + ProposalStore.maxRevisionAge + 1)
        _ = try store.addRevision(UUID(), brief: 0, brief("x", step: nil), at: later)
        #expect(try store.revision(id, brief: 0, 3) == nil && store.revision(id, brief: 0, 1) == nil)
    }

    /// An engine with a batch of three briefs of independent steps.
    func batch(_ harness: EngineHarness) async throws -> (HostEngine, SupervisorService, UUID, [SessionBrief]) {
        let (engine, supervisor, _) = try await Tests.engineWithBrief(harness)
        let plan = try BoardStore(store: harness.store).save(
            PlanDraft(goalId: nil, goalTitle: "Batch", projectPath: harness.projectPath,
                      steps: [DraftStep(title: "A", workflow: .implement), DraftStep(title: "B", workflow: .implement),
                              DraftStep(title: "C", workflow: .implement)], baseRevision: nil),
            id: UUID(), at: harness.clock.now)
        let briefs = plan.steps.map { brief("Do \($0.title)", step: $0.id) }
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBriefs(briefs))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        let record = try #require(try ProposalStore(store: harness.store).latest(thread: harness.projectPath, limit: 1).first)
        return (engine, supervisor, record.proposal.id, briefs)
    }

    @Test func aBatchIsProvenOnceForItsOrderedListAndEachRowOnce() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, id, briefs) = try await batch(harness)
        let key = LaptopKey()
        let client = laptop(key)
        let rows = [0, 2]
        func start(_ row: Int, batch: [Int], _ proof: PresenceProof, revision: Int? = nil) async -> [ServerMessage] {
            await engine.handle(.startSession(
                projectPath: harness.projectPath, prompt: briefs[row].prompt, permissionMode: .rules, proof: proof,
                origin: StartOrigin(proposal: id, brief: row, revision: revision, batch: batch)), client: client)
        }
        let invalid = [ServerMessage.error(PresenceGate.Refusal.invalid.message)]
        // A list in another order, or with one brief swapped, proves nothing.
        let reordered = try key.proof(.startBriefs(proposalId: id, rows: [2, 0], contents: [briefs[2], briefs[0]]), at: harness.clock.now)
        #expect(await start(0, batch: rows, reordered) == invalid)
        let swapped = try key.proof(.startBriefs(proposalId: id, rows: rows, contents: [briefs[0], briefs[1]]), at: harness.clock.now)
        #expect(await start(0, batch: rows, swapped) == invalid)
        // The right list: each ticked row starts with the one proof, once; another row does not.
        let proof = try key.proof(.startBriefs(proposalId: id, rows: rows, contents: [briefs[0], briefs[2]]), at: harness.clock.now)
        #expect(await start(1, batch: rows, proof) == [.error(HostEngine.badBatch)])
        #expect(await start(0, batch: rows, proof, revision: 1) == [.error(HostEngine.badBatch)])
        #expect(await start(0, batch: rows, proof).isStarted)
        #expect(await start(0, batch: rows, proof) == [.error(PresenceGate.Refusal.replayed.message)])
        #expect(await start(2, batch: rows, proof).isStarted)
        #expect(try harness.store.sessions().count == 2)
        // A started row of a batch still open is not edited.
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: briefs[0]), client: nil)
            == [.error(SupervisorService.alreadyStarted)])
        // A list too long is refused outright, whoever asks.
        #expect(await engine.handle(.startSession(
            projectPath: harness.projectPath, prompt: briefs[0].prompt, origin: StartOrigin(proposal: id, brief: 0, batch: [0, 1, 2, 3, 4])))
            == [.error(HostEngine.badBatch)])
        #expect(HostEngine.proofUse(.listProjects) == nil)
    }

    @Test func aStartWhoseStoredContentIsMissingIsRefusedOutright() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let stored = try #require(try supervisor.storedBrief(id, index: 0))
        let key = LaptopKey()
        let client = laptop(key)
        let unknown = StartOrigin(proposal: id, brief: 0, revision: 5)
        // A proof over the empty hash fits nothing any more: the request is refused before presence.
        let empty = try key.proof(.startBrief(proposalId: id, brief: 0, briefHash: ""), at: harness.clock.now)
        for (mode, proof) in [(PermissionMode.rules, Optional(empty)), (.bypass, nil)] {
            #expect(await engine.handle(.startSession(
                projectPath: harness.projectPath, prompt: stored.prompt, permissionMode: mode, proof: proof, origin: unknown), client: client)
                == [.error(SupervisorService.unknownProposal)])
        }
        // Locally too, an unknown revision or record is refused before any claim.
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: stored.prompt, origin: unknown))
            == [.error(SupervisorService.unknownProposal)])
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: "x", origin: StartOrigin(proposal: UUID())))
            == [.error(SupervisorService.unknownProposal)])
        #expect(await supervisor.startRefusal(unknown, projectPath: harness.projectPath) == SupervisorService.unknownProposal)
        // The batch variants: a revision, a repeated row, the start's row left out, an unknown row.
        let batchProof = try key.proof(.startBriefs(proposalId: id, rows: [0], listHash: ""), at: harness.clock.now)
        for batch in [StartOrigin(proposal: id, brief: 0, revision: 1, batch: [0]), StartOrigin(proposal: id, brief: 0, batch: [0, 0]),
                      StartOrigin(proposal: id, brief: 0, batch: [1]), StartOrigin(proposal: id, brief: 0, batch: [0, 3])] {
            #expect(await engine.handle(.startSession(
                projectPath: harness.projectPath, prompt: stored.prompt, permissionMode: .rules, proof: batchProof, origin: batch), client: client)
                == [.error(HostEngine.badBatch)])
        }
        #expect(try harness.store.sessions().isEmpty)
        #expect(try ProposalStore(store: harness.store).starts(id).isEmpty)
    }

    @Test func aStoreThatCannotBeReadRefusesEveryBriefStart() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        // The records cannot be read: each check refuses, none lets the start through.
        try harness.store.rawDatabase.execute("DROP TABLE supervisor_proposals")
        try harness.store.rawDatabase.execute("CREATE VIEW supervisor_proposals AS SELECT 1 AS id")
        let request = HostEngine.NewSession(
            projectPath: harness.projectPath, prompt: "Do it", mode: .rules, agent: .claude, model: nil, effort: nil,
            isolation: .sameCheckout, origin: origin)
        #expect(await engine.briefStartMismatch(request) == HostErrorText.storeFailure)
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, brief: 0, revision: 1), projectPath: harness.projectPath)
            == HostErrorText.storeFailure)
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: "Do it", origin: origin))
            == [.error(HostErrorText.storeFailure)])
        // A service over such a store says so when it starts, and runs on.
        let logs = Mutex<[String]>([])
        _ = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { [] },
            timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { harness.clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } })
        #expect(logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: could not prepare the proposal tables") })
    }

    @Test func goalsKeepTheOrderTheUserGives() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, _) = try await Tests.engineWithBrief(harness)
        let board = BoardStore(store: harness.store)
        let made = try ["B", "C"].map { title in
            try board.save(PlanDraft(goalId: nil, goalTitle: title, projectPath: harness.projectPath, steps: [], baseRevision: nil),
                           id: UUID(), at: harness.clock.now)
        }
        let first = try #require(try board.board().first)
        let order = [made[1].goal.id, first.goal.id, made[0].goal.id]
        #expect(await supervisor.handle(.orderGoals(ids: order), client: nil) == [])
        #expect(try board.board().map(\.goal.id) == order)
        // Each id once, every one a goal, all of one project; a removed goal leaves the order.
        let global = try board.save(PlanDraft(goalId: nil, goalTitle: "G", projectPath: nil, steps: [], baseRevision: nil),
                                    id: UUID(), at: harness.clock.now)
        for bad in [[order[0], order[0]], [order[0], UUID()], [order[0], global.goal.id], []] {
            #expect(await supervisor.handle(.orderGoals(ids: bad), client: nil) == [.error(SupervisorService.message(for: .unknownGoal))])
        }
        // Every open goal of the project, or none is moved; a closed goal is not ordered.
        #expect(await supervisor.handle(.orderGoals(ids: [order[0], order[1]]), client: nil)
            == [.error(SupervisorService.message(for: .partialOrder))])
        try board.setGoal(order[2], status: .done, follows: nil)
        #expect(await supervisor.handle(.orderGoals(ids: [order[1], order[0], order[2]]), client: nil)
            == [.error(SupervisorService.message(for: .partialOrder))])
        // Many closed goals do not count against the limit.
        for n in 0..<(BoardLimits.orderedGoals + 2) {
            let closed = try board.save(PlanDraft(goalId: nil, goalTitle: "Old \(n)", projectPath: harness.projectPath, steps: [], baseRevision: nil),
                                        id: UUID(), at: harness.clock.now)
            try board.setGoal(closed.goal.id, status: .dropped, follows: nil)
        }
        #expect(await supervisor.handle(.orderGoals(ids: [order[1], order[0]]), client: nil) == [])
        #expect(try board.board().prefix(2).map(\.goal.id) == [order[1], order[0]])
        #expect(throws: BoardStore.Failure.unknownGoal) { try board.order(goals: Array(repeating: UUID(), count: BoardLimits.orderedGoals + 1)) }
        try board.remove(goal: order[0])
        #expect(try board.board().first?.goal.id == order[1])
        // A board that cannot be read refuses the order.
        try harness.store.rawDatabase.execute("DROP TABLE supervisor_goals")
        try harness.store.rawDatabase.execute("CREATE VIEW supervisor_goals AS SELECT 1 AS id")
        #expect(await supervisor.handle(.orderGoals(ids: [order[1]]), client: nil) == [.error(HostErrorText.storeFailure)])
    }
}

/// A14 briefings are offered four read tools and never a proposal, `propose_session` included.
@Suite struct BriefingToolTests {
    @Test func aBriefingCanNeverReachProposeSession() async {
        var context = fullContext(.briefing)
        context.isWake = true
        context.allowsPanelProposals = true
        let offered = SupervisorTools.registry.offered(in: context)
        #expect(offered.count == 4 && offered.allSatisfy(\.isReadOnly))
        #expect(Set(offered.map(\.name)) == SupervisorTool.briefingTools)
        #expect(!offered.contains { $0.name == DelegationTools.proposeSession || $0.name == DelegationTools.proposeSessions })
        var allowance = RunAllowance(kind: .briefing)
        let called = await SupervisorTools.registry.call(
            DelegationTools.proposeSession, input: .object(["prompt": .string("Fix login")]), context: context, allowance: &allowance)
        #expect(called == .refused("unknown tool or missing arguments"))
    }
}
