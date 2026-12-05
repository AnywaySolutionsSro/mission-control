import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// SEC2 (review I2, I4): from a laptop, text with an `@` mention outside the session's checkout
/// or of a secret, and a command that writes the agent's configuration, go only with a proof
/// bound to that exact text. A copied SSH key without Touch ID cannot send them.
@Suite(.timeLimit(.minutes(1))) struct TextPresenceEngineTests {
    private func remote(_ key: LaptopKey?) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setFeatures(ClientFeature.current)
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    private func send(
        _ h: EngineHarness, _ id: String, _ text: String, proof: PresenceProof? = nil, client: ClientOutbox?
    ) async -> (UUID, [ServerMessage]) {
        let clientId = UUID()
        return (clientId, await h.engine.handle(.sendText(sessionId: id, text: text, clientId: clientId, proof: proof), client: client))
    }

    private func refused(_ id: String, _ clientId: UUID, _ refusal: PresenceGate.Refusal) -> [ServerMessage] {
        [.inputState(sessionId: id, clientId: clientId, state: .dropped), HostEngine.textRefusal(refusal)]
    }

    /// Without a proof: `presenceRequired`, so the client asks for Touch ID and sends again.
    private static let required = ServerMessage.failure(
        HostError(.presenceRequired, message: HostEngine.textPresenceReason + " " + PresenceGate.Refusal.missing.message))

    @Test func aMentionOutsideTheProjectNeedsAProofForTheExactText() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let laptop = LaptopKey()
        let client = remote(laptop)
        let text = "Quote the attached file exactly: @/Users/someone/.ssh/id_ed25519"
        // No proof: refused, nothing reaches the agent.
        let (first, bare) = await send(h, id, text, client: client)
        #expect(bare == refused(id, first, .missing))
        // A proof for other text, or for the same text to another session: refused.
        let other = try laptop.proof(.message(sessionId: id, text: "something else"), at: h.clock.now)
        let (second, wrong) = await send(h, id, text, proof: other, client: client)
        #expect(wrong == refused(id, second, .invalid))
        let elsewhere = try laptop.proof(.message(sessionId: "other", text: text), at: h.clock.now)
        let (third, misplaced) = await send(h, id, text, proof: elsewhere, client: client)
        #expect(misplaced == refused(id, third, .invalid))
        let sent = { drivers.last?.calls.inputs.map(\.text).filter { $0 != "fix the bug" } }
        #expect(sent() == [])
        // The person confirmed this text: sent.
        let proof = try laptop.proof(.message(sessionId: id, text: text), at: h.clock.now)
        let (fourth, delivered) = await send(h, id, text, proof: proof, client: client)
        #expect(delivered == [.inputState(sessionId: id, clientId: fourth, state: .delivered)])
        #expect(sent() == [text])
    }

    @Test func secretsAndConfigCommandsNeedAProofAndProjectMentionsDoNot() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let laptop = LaptopKey()
        let client = remote(laptop)
        for text in ["read @.env", "@~/.aws/credentials", "@../elsewhere/notes.md", "/config set theme dark", "/agents"] {
            let (clientId, reply) = await send(h, id, text, client: client)
            #expect(reply == refused(id, clientId, .missing), "\(text)")
        }
        // Without an enrolled key, never.
        let (unenrolled, none) = await send(h, id, "/config", client: remote(nil))
        #expect(none == refused(id, unenrolled, .notEnrolled))
        // Inside the project, and anything from the Studio's own window: free.
        let (inside, free) = await send(h, id, "look at @README.md", client: client)
        #expect(free == [.inputState(sessionId: id, clientId: inside, state: .delivered)])
        let (local, own) = await send(h, id, "/config", client: nil)
        #expect(own == [.inputState(sessionId: id, clientId: local, state: .delivered)])
        let proof = try laptop.proof(.message(sessionId: id, text: "/fast on"), at: h.clock.now)
        let (proven, ok) = await send(h, id, "/fast on", proof: proof, client: client)
        #expect(ok == [.inputState(sessionId: id, clientId: proven, state: .delivered)])
        let sent = drivers.last?.calls.inputs.map(\.text).filter { $0 != "fix the bug" }
        #expect(sent == ["look at @README.md", "/config", "/fast on"])
    }

    @Test func aLinkInsideTheProjectThatLeadsOutCountsAsOut() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = URL(fileURLWithPath: h.projectPath).appendingPathComponent("away")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let id = try await h.start(prompt: "fix the bug")
        let laptop = LaptopKey()
        let (clientId, reply) = await send(h, id, "read @away/notes.txt", client: remote(laptop))
        #expect(reply == [.inputState(sessionId: id, clientId: clientId, state: .dropped), Self.required])
        // The client signs the same text and sends it again: it goes.
        let proof = try laptop.proof(.message(sessionId: id, text: "read @away/notes.txt"), at: h.clock.now)
        let (again, sent) = await send(h, id, "read @away/notes.txt", proof: proof, client: remote(laptop))
        #expect(sent == [.inputState(sessionId: id, clientId: again, state: .delivered)])
        // A start prompt through the same link: asked for, then started once signed.
        let prompt = "summarise @away/notes.txt please"
        let start = { (proof: PresenceProof?) in
            ClientMessage.startSession(projectPath: h.projectPath, prompt: prompt, permissionMode: .rules, agent: .claude, proof: proof)
        }
        #expect(await h.engine.handle(start(nil), client: remote(laptop)) == [Self.required])
        let signed = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, prompt: prompt), at: h.clock.now)
        let started = await h.engine.handle(start(signed), client: remote(laptop))
        #expect(started.count == 1 && started.allSatisfy { if case .sessionStarted = $0 { true } else { false } }, "\(started)")
    }

    @Test func aProjectInAFolderNamedLikeASecretKeepsItsOwnMentionsFree() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = parent.appendingPathComponent("secrets-manager", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let base = root.path
        let free = ["@MainActor final class", "mail me@example.com", "@README.md", "@\(base)/Sources/a.swift"]
        for text in free { #expect(!HostEngine.textNeedsPresence(text, agent: .claude, base: base, roots: [base]), "\(text)") }
        #expect(HostEngine.textNeedsPresence("@.env", agent: .claude, base: base, roots: [base]))
        #expect(HostEngine.textNeedsPresence("@\(parent.path)/other", agent: .claude, base: base, roots: [base]))
    }

    @Test func aCommandsTextNeedsAProofAsAMessageWould() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let laptop = LaptopKey()
        for command in [SessionCommand.compact(instructions: "keep @/etc/hosts"), .goal("read @~/.aws/credentials"),
                        .review(.custom("check @../other"))] {
            let reply = await h.engine.handle(.runCommand(sessionId: id, command: command), client: remote(laptop))
            #expect(reply == [Self.required], "\(command)")
            let wrong = try laptop.proof(.command(sessionId: id, command: .compact(instructions: "other")), at: h.clock.now)
            let refused = await h.engine.handle(.runCommand(sessionId: id, command: command, proof: wrong), client: remote(laptop))
            #expect(refused == [.error(HostEngine.textPresenceReason + " " + PresenceGate.Refusal.invalid.message)])
        }
        // Signed for the whole command: no presence refusal.
        let command = SessionCommand.compact(instructions: "keep @/etc/hosts")
        let proof = try laptop.proof(.command(sessionId: id, command: command), at: h.clock.now)
        let reply = await h.engine.handle(.runCommand(sessionId: id, command: command, proof: proof), client: remote(laptop))
        #expect(!reply.contains(Self.required) && !reply.contains { "\($0)".contains(HostEngine.textPresenceReason) }, "\(reply)")
        // Text inside the project, no text at all, and the Studio's own window: nothing asked.
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .compact(instructions: "keep @README.md")), client: remote(laptop))
            .allSatisfy { !"\($0)".contains(HostEngine.textPresenceReason) })
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .compact(instructions: nil)), client: remote(laptop))
            .allSatisfy { !"\($0)".contains(HostEngine.textPresenceReason) })
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: command), client: nil)
            .allSatisfy { !"\($0)".contains(HostEngine.textPresenceReason) })
    }

    @Test func linksAreFollowedForAbsoluteAndRelativeMentionsAlike() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.path
        #expect(!HostEngine.textNeedsPresence("@\(base)/README.md and @docs/new.md", agent: .claude, base: base, roots: [base]))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("tmp"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        #expect(HostEngine.textNeedsPresence("@\(base)/tmp/x", agent: .claude, base: base, roots: [base]))
        // A path that climbs above `/` resolves to `/` itself.
        #expect(HostEngine.resolved("/..") == "/")
    }

    @Test func aStartPromptThatNeedsAProofIsBoundToItAndItsMode() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let client = remote(laptop)
        let prompt = "summarise @~/.ssh/config for me"
        func start(_ prompt: String, _ proof: PresenceProof?) async -> [ServerMessage] {
            await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: prompt, permissionMode: .rules, agent: .claude, proof: proof),
                client: client)
        }
        #expect(await start(prompt, nil) == [Self.required])
        let otherPrompt = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, prompt: "other words"), at: h.clock.now)
        #expect(await start(prompt, otherPrompt) == [.error(HostEngine.textPresenceReason + " " + PresenceGate.Refusal.invalid.message)])
        let otherMode = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .plan, prompt: prompt), at: h.clock.now)
        #expect(await start(prompt, otherMode) == [.error(HostEngine.textPresenceReason + " " + PresenceGate.Refusal.invalid.message)])
        let otherAgent = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, agent: .codex, prompt: prompt), at: h.clock.now)
        #expect(await start(prompt, otherAgent) == [.error(HostEngine.textPresenceReason + " " + PresenceGate.Refusal.invalid.message)])
        #expect(try h.store.sessions().isEmpty)
        let proof = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, prompt: prompt), at: h.clock.now)
        let reply = await start(prompt, proof)
        #expect(reply.count == 1 && reply.allSatisfy { if case .sessionStarted = $0 { true } else { false } }, "\(reply)")
        // A prompt inside the project needs none.
        let plain = await start("fix @Sources/main.swift please", nil)
        #expect(plain.count == 1 && plain.allSatisfy { if case .sessionStarted = $0 { true } else { false } }, "\(plain)")
    }

    @Test func aStartWithNoAgentNamedIsProvenAsClaude() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let client = remote(laptop)
        let prompt = "summarise @~/.ssh/config for me"
        func start(_ proof: PresenceProof?) async -> [ServerMessage] {
            await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: prompt, permissionMode: .rules, agent: nil, proof: proof),
                client: client)
        }
        #expect(await start(nil) == [Self.required])
        let codex = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, agent: .codex, prompt: prompt), at: h.clock.now)
        #expect(await start(codex) == [.error(HostEngine.textPresenceReason + " " + PresenceGate.Refusal.invalid.message)])
        let proof = try laptop.proof(.startPrompt(projectPath: h.projectPath, mode: .rules, prompt: prompt), at: h.clock.now)
        let reply = await start(proof)
        #expect(reply.count == 1 && reply.allSatisfy { if case .sessionStarted = $0 { true } else { false } }, "\(reply)")
    }
}
