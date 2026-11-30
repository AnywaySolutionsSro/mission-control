import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF2 (Z3 M3 and the engine audit): carrying out a proposed plan, note or note retirement from
/// a laptop needs a proof bound to the record's stored action. The proof on `actOnProposal`
/// is read by the engine's presence gate, and by nothing else.
@Suite(.timeLimit(.minutes(1))) struct ProposalActPresenceTests {
    func laptop(_ key: LaptopKey) -> ClientOutbox {
        let client = ClientOutbox()
        client.setFeatures(ClientFeature.current)
        client.setPresence(.remote(key: key.raw))
        return client
    }

    /// Records `action` as a proposal of the harness's project and returns its id.
    func propose(_ action: ThreadAction, _ harness: EngineHarness, _ supervisor: SupervisorService) async throws -> UUID {
        let message = ThreadMessage(
            id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x", at: harness.clock.now, ideaId: nil, action: action)
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        return try #require(try ProposalStore(store: harness.store).latest(thread: harness.projectPath, limit: 1).first).proposal.id
    }

    @Test func aPlanANoteAndARetirementNeedAProofOfTheirStoredAction() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, briefOrigin) = try await SupervisorProposalServiceTests.engineWithBrief(harness)
        let key = LaptopKey()
        let client = laptop(key)
        let plan = ThreadAction.savePlan(PlanDraft(
            goalId: nil, goalTitle: "Another", projectPath: harness.projectPath, steps: [DraftStep(title: "A", workflow: .plan)],
            baseRevision: nil))
        let note = ThreadAction.saveNote(projectPath: harness.projectPath, text: "Tests run with make test", kind: nil, reason: nil, scope: nil)
        for action in [plan, note] {
            let id = try await propose(action, harness, supervisor)
            // No proof, or a proof of other content or of another record: refused, nothing done.
            #expect(await engine.handle(.actOnProposal(id: id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
            let other = try key.proof(.actOnProposal(proposalId: id, action: .retireNote(noteId: UUID(), reason: "r", replacement: nil)),
                                      at: harness.clock.now)
            #expect(await engine.handle(.actOnProposal(id: id, proof: other), client: client) == [.error(PresenceGate.Refusal.invalid.message)])
            let elsewhere = try key.proof(.actOnProposal(proposalId: UUID(), action: action), at: harness.clock.now)
            #expect(await engine.handle(.actOnProposal(id: id, proof: elsewhere), client: client)
                == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(try ProposalStore(store: harness.store).record(id)?.proposal.state == .open)
            // The proof of the stored action carries it out.
            let proof = try key.proof(.actOnProposal(proposalId: id, action: action), at: harness.clock.now)
            #expect(await engine.handle(.actOnProposal(id: id, proof: proof), client: client) == [])
            #expect(try ProposalStore(store: harness.store).record(id)?.proposal.state == .done)
        }
        // The Studio's own window needs none.
        let local = try await propose(plan, harness, supervisor)
        #expect(await engine.handle(.actOnProposal(id: local), client: nil) == [])
        // A brief only opens the start sheet: no proof is asked for it (its start is proven).
        let briefId = try #require(briefOrigin.proposalId)
        #expect(await engine.handle(.actOnProposal(id: briefId), client: client).allSatisfy { $0.errorText == nil })
        // An unknown record asks for nothing; the supervisor refuses it.
        #expect(await engine.handle(.actOnProposal(id: UUID()), client: client) == [.error(SupervisorService.unknownProposal)])
    }

    @Test func theStatementIsBoundToTheRecordAndItsAction() throws {
        let id = UUID()
        let note = ThreadAction.retireNote(noteId: UUID(), reason: "old", replacement: nil)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let message = PresenceStatement.actOnProposal(proposalId: id, action: note).message(signedAt: at)
        #expect(String(decoding: message, as: UTF8.self).hasPrefix("mc-presence-1|proposal-act|\(id.uuidString.lowercased())|"))
        #expect(PresenceStatement.actOnProposal(proposalId: id, action: note) != .actOnProposal(proposalId: UUID(), action: note))
        #expect(SupervisorService.actNeedsPresence(note))
        #expect(!SupervisorService.actNeedsPresence(.giveGrant(GrantDraft(
            scope: .controlOwnSessions, projectPath: "/p", goalId: nil, durationSeconds: 3_600)!)))
    }

    /// A store that cannot say what the record holds refuses a laptop's act.
    @Test func anUnreadableStoreRefusesALaptopsAct() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _, origin) = try await SupervisorProposalServiceTests.engineWithBrief(harness)
        try harness.store.rawDatabase.execute("DROP TABLE supervisor_proposals")
        try harness.store.rawDatabase.execute("CREATE TABLE supervisor_proposals (id TEXT)")
        let replies = await engine.handle(.actOnProposal(id: try #require(origin.proposalId)), client: laptop(LaptopKey()))
        #expect(replies == [.error(HostErrorText.storeFailure)])
    }
}
