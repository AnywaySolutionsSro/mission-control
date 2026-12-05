import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// SEC4: a start's proof binds its isolation, model and effort too, and a laptop that signs
/// the old start is told to update Octopod.
@Suite(.timeLimit(.minutes(2))) struct StartBindingTests {
    private func laptop(_ key: LaptopKey, features: Set<ClientFeature> = ClientFeature.current) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setFeatures(features)
        outbox.setPresence(.remote(key: key.raw))
        return outbox
    }

    @Test func aProofForAnotherCheckoutModelOrEffortDoesNotStart() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let key = LaptopKey()
        let client = laptop(key)
        let start = ClientMessage.startSession(
            projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, model: "opus", effort: "high", isolation: .worktree)
        func signed(isolation: SessionIsolation?, model: String?, effort: String?) throws -> PresenceProof {
            try key.proof(
                .start(
                    projectPath: h.projectPath, mode: .bypass, agent: .claude, prompt: nil, conversationId: nil,
                    isolation: isolation, model: model, effort: effort),
                at: h.clock.now)
        }
        func send(_ proof: PresenceProof) async -> [ServerMessage] {
            guard case .startSession(let p, let pr, let m, let a, let mo, let e, let i, _, let o, let t) = start else { return [] }
            return await h.engine.handle(
                .startSession(projectPath: p, prompt: pr, permissionMode: m, agent: a, model: mo, effort: e, isolation: i, proof: proof,
                              origin: o, title: t),
                client: client)
        }
        let invalid = [ServerMessage.error(PresenceGate.Refusal.invalid.message)]
        #expect(await send(try signed(isolation: nil, model: "opus", effort: "high")) == invalid)
        #expect(await send(try signed(isolation: .worktree, model: "sonnet", effort: "high")) == invalid)
        #expect(await send(try signed(isolation: .worktree, model: "opus", effort: nil)) == invalid)
        #expect(await send(try signed(isolation: .worktree, model: "opus", effort: "high")) != invalid)
        // A resume binds its model and effort as well.
        let resume = try key.proof(
            .start(projectPath: h.projectPath, mode: .bypass, agent: .claude, prompt: nil, conversationId: "c1", model: "opus"),
            at: h.clock.now)
        let resumed = await h.engine.handle(
            .resumeConversation(projectPath: h.projectPath, agent: .claude, conversationId: "c1", permissionMode: .bypass, model: "sonnet", proof: resume),
            client: client)
        #expect(resumed == invalid)
    }

    @Test func anOlderLaptopsStartIsToldToUpdate() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let key = LaptopKey()
        let old = laptop(key, features: [.structuredErrors])
        let proof = try key.proof(.start(projectPath: h.projectPath, mode: .bypass), at: h.clock.now)
        let start = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, proof: proof)
        let replies = await h.engine.handle(start, client: old)
        #expect(replies.count == 1)
        guard case .failure(let error)? = replies.first else { return #expect(replies == [.error(HostEngine.oldLaptopRefusal)]) }
        #expect(error.message == HostEngine.oldLaptopRefusal)
        // The relay's attach is no client's form: its refusal stays the gate's own.
        #expect(!HostEngine.isBoundForm(.attach(window: "login-claude")))
        #expect(!HostEngine.isBoundForm(.start(projectPath: "/p", mode: .bypass)))
        #expect(HostEngine.isBoundForm(.deleteNote(projectPath: "/p", id: UUID())))
        #expect(try h.store.sessions().isEmpty)
    }

    /// SEC4: a prompt that needs Touch ID signs the checkout, model and effort as well.
    @Test func aPromptsProofForAnotherCheckoutModelOrEffortDoesNotStart() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let key = LaptopKey()
        let client = laptop(key)
        let prompt = "summarise @~/.ssh/config for me"
        func signed(_ isolation: SessionIsolation?, _ model: String?, _ effort: String?) throws -> PresenceProof {
            try key.proof(
                .startPrompt(projectPath: h.projectPath, mode: .rules, prompt: prompt, isolation: isolation, model: model, effort: effort),
                at: h.clock.now)
        }
        func send(_ proof: PresenceProof) async -> [ServerMessage] {
            await h.engine.handle(
                .startSession(
                    projectPath: h.projectPath, prompt: prompt, permissionMode: .rules, model: "opus", effort: "high",
                    isolation: .worktree, proof: proof),
                client: client)
        }
        for wrong in [try signed(nil, "opus", "high"), try signed(.worktree, "sonnet", "high"), try signed(.worktree, "opus", nil)] {
            let replies = await send(wrong)
            #expect(replies.count == 1 && "\(replies)".contains(PresenceGate.Refusal.invalid.message), "\(replies)")
        }
        let right = await send(try signed(.worktree, "opus", "high"))
        #expect(!"\(right)".contains(PresenceGate.Refusal.invalid.message), "\(right)")
    }
}
