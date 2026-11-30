import Foundation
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
            == [.error(SessionBriefCheck.effortNeedsModel)])
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: brief("x", step: stored.stepId, model: "opus")), client: nil)
            == [.error(SessionBriefCheck.catalogUnknown)])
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
        #expect(await start(revised.prompt, proof) == [])
        #expect(try harness.store.sessions().count == 1)
        // Once started (the record is done), the brief is not edited again.
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: revised), client: nil)
            == [.error(SupervisorService.proposalDone)])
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
        #expect(SupervisorService.revisionRefusal(of: brief("a", step: step), brief("b", step: step)) == nil)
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
        #expect(await start(1, batch: rows, proof) == invalid)
        #expect(await start(0, batch: rows, proof, revision: 1) == invalid)
        #expect(await start(0, batch: rows, proof) == [])
        #expect(await start(0, batch: rows, proof) == [.error(PresenceGate.Refusal.replayed.message)])
        #expect(await start(2, batch: rows, proof) == [])
        #expect(try harness.store.sessions().count == 2)
        // A started row of a batch still open is not edited.
        #expect(await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: briefs[0]), client: nil)
            == [.error(SupervisorService.alreadyStarted)])
        // A list too long, repeated, or naming a brief the record lacks is never matched.
        let statement = { (batch: [Int]) in
            try await engine.presenceStatement(for: .startSession(
                projectPath: harness.projectPath, prompt: "x", origin: StartOrigin(proposal: id, brief: 0, batch: batch)))?.0
        }
        #expect(try await statement([0, 0]) == .startBriefs(proposalId: id, rows: [0, 0], listHash: ""))
        #expect(try await statement([0, 1, 2, 3, 4]) == .startBriefs(proposalId: id, rows: [0, 1, 2, 3, 4], listHash: ""))
        #expect(try await statement([0, 7]) == .startBriefs(proposalId: id, rows: [0, 7], listHash: ""))
        #expect(HostEngine.proofUse(.listProjects) == nil)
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
        #expect(throws: BoardStore.Failure.unknownGoal) { try board.order(goals: Array(repeating: UUID(), count: BoardLimits.orderedGoals + 1)) }
        try board.remove(goal: order[0])
        #expect(try board.board().map(\.goal.id).prefix(2) == [order[1], order[2]])
    }
}
