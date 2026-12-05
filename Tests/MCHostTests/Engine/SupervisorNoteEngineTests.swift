import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// S8: the engine hands both notes messages to the supervisor. From a laptop each note change
/// needs a presence proof bound to the note and its text (SEC1 I3).
@Suite struct SupervisorNoteEngineTests {
    struct Rig {
        let harness: EngineHarness
        let supervisor: SupervisorService
        let engine: HostEngine

        init() throws {
            let harness = try EngineHarness()
            let project = ProjectInfo(name: "demo", path: harness.projectPath)
            let supervisor = SupervisorService(
                store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
                projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
                clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
            self.harness = harness
            self.supervisor = supervisor
            engine = HostEngine(
                store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: harness.paths, config: harness.config, clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: harness.paths.root),
                review: ChangeReview.none, agentEnvironment: { [:] })
        }

        var path: String { harness.projectPath }

        /// A client on the project page; its later pushes land in the recorder.
        func open(_ outbox: ClientOutbox = ClientOutbox()) async -> OutboxRecorder {
            let recorder = OutboxRecorder(outbox)
            _ = await engine.handle(.openProject(projectPath: path), client: outbox)
            return recorder
        }
    }

    @Test(.timeLimit(.minutes(1))) func theEngineRoutesBothMessagesToTheSupervisor() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let recorder = await rig.open()
        defer { recorder.stop() }
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "We release on Fridays"),
                                        client: recorder.outbox) == [])
        #expect(await recorder.waitFor { $0.compactMap(\.projectStateValue).count == 1 })
        let added = try #require(recorder.messages.compactMap(\.projectStateValue).last)
        #expect(added.notes.map(\.text) == ["We release on Fridays"])
        let id = try #require(added.notes.first?.id)
        #expect(await rig.engine.handle(.deleteSupervisorNote(projectPath: rig.path, id: id), client: recorder.outbox) == [])
        #expect(await recorder.waitFor { $0.compactMap(\.projectStateValue).count == 2 })
        #expect(recorder.messages.compactMap(\.projectStateValue).last?.notes == [])
    }

    @Test(.timeLimit(.minutes(1))) func aLaptopNeedsAProofForEachNoteChangeAndAnUnknownProjectIsRefused() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        laptop.setFeatures(ClientFeature.current)
        let recorder = await rig.open(laptop)
        defer { recorder.stop() }
        let now = rig.harness.clock.now
        func add(_ text: String, _ proof: PresenceProof?, path: String? = nil) async -> [ServerMessage] {
            await rig.engine.handle(.addSupervisorNote(projectPath: path ?? rig.path, text: text, proof: proof), client: laptop)
        }
        // A copied key: no proof. A proof for other words. Neither stores anything.
        #expect(await add("Keep it", nil) == [.error(PresenceGate.Refusal.missing.message)])
        let other = try key.proof(.addNote(projectPath: rig.path, text: "Keep that"), at: now)
        #expect(await add("Keep it", other) == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await rig.supervisor.notes(projectPath: rig.path).isEmpty)
        let proof = try key.proof(.addNote(projectPath: rig.path, text: "Keep it"), at: now)
        #expect(await add("Keep it", proof) == [])
        // The same proof again is a replay.
        #expect(await add("Keep it", proof) == [.error(PresenceGate.Refusal.replayed.message)])
        let id = try #require(await rig.supervisor.notes(projectPath: rig.path).first?.id)
        #expect(await add("x", try key.proof(.addNote(projectPath: "/nope", text: "x"), at: now), path: "/nope") == [.error("unknown project")])
        func delete(_ path: String, _ proof: PresenceProof?) async -> [ServerMessage] {
            await rig.engine.handle(.deleteSupervisorNote(projectPath: path, id: id, proof: proof), client: laptop)
        }
        #expect(await delete(rig.path, nil) == [.error(PresenceGate.Refusal.missing.message)])
        #expect(await delete(rig.path, try key.proof(.deleteNote(projectPath: rig.path, id: UUID()), at: now))
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await delete("/nope", try key.proof(.deleteNote(projectPath: "/nope", id: id), at: now)) == [.error("unknown project")])
        #expect(await rig.supervisor.notes(projectPath: rig.path).count == 1)
        #expect(await delete(rig.path, try key.proof(.deleteNote(projectPath: rig.path, id: id), at: now)) == [])
        #expect(await rig.supervisor.notes(projectPath: rig.path).isEmpty)
    }

    /// The memory view's edit and check, from a laptop: bound to the note and the new text.
    @Test(.timeLimit(.minutes(1))) func aLaptopNeedsAProofToEditOrConfirmANote() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "Old words")) == [])
        let id = try #require(await rig.supervisor.notes(projectPath: rig.path).first?.id)
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        laptop.setFeatures(ClientFeature.current)
        let now = rig.harness.clock.now
        func edit(_ proof: PresenceProof?) async -> [ServerMessage] {
            await rig.engine.handle(.editNote(id: id, text: "New words", proof: proof), client: laptop)
        }
        #expect(await edit(nil) == [.error(PresenceGate.Refusal.missing.message)])
        #expect(await edit(try key.proof(.editNote(id: id, text: "Other words"), at: now)) == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await edit(try key.proof(.confirmNote(id: id), at: now)) == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await rig.supervisor.notes(projectPath: rig.path).map(\.text) == ["Old words"])
        let proof = try key.proof(.editNote(id: id, text: "New words"), at: now)
        #expect(await edit(proof) != [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await rig.supervisor.notes(projectPath: rig.path).map(\.text) == ["New words"])
        #expect(await edit(proof) == [.error(PresenceGate.Refusal.replayed.message)])
        func confirm(_ proof: PresenceProof?) async -> [ServerMessage] {
            await rig.engine.handle(.confirmNote(id: id, proof: proof), client: laptop)
        }
        #expect(await confirm(nil) == [.error(PresenceGate.Refusal.missing.message)])
        #expect(await confirm(try key.proof(.confirmNote(id: UUID()), at: now)) == [.error(PresenceGate.Refusal.invalid.message)])
        let confirmed = try key.proof(.confirmNote(id: id), at: now)
        #expect(await confirm(confirmed) != [.error(PresenceGate.Refusal.missing.message)])
        #expect(await confirm(confirmed) == [.error(PresenceGate.Refusal.replayed.message)])
    }

    @Test(.timeLimit(.minutes(1))) func aNoteOverItsLimitIsRefusedBeforeTheStore() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let long = String(repeating: "x", count: SupervisorNoteLimits.maxBytes + 1)
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: long))
            == [.error("a note is at most 500 bytes")])
        let exact = String(repeating: "x", count: SupervisorNoteLimits.maxBytes)
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: exact)) == [])
        #expect(await rig.supervisor.notes(projectPath: rig.path).map(\.text) == [exact])
    }

    /// A note that looks like a credential never reaches the store, whether it comes from the
    /// list's field (typed or pasted) or a card, or from a laptop.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "ghp_" + String(repeating: "a1B2", count: 9), "GITHUB_TOKEN=abc123def456", "deploy with OPENAI_API_KEY=x",
    ])
    func aSecretIsRefusedWhoeverSendsIt(_ text: String) async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        laptop.setFeatures(ClientFeature.current)
        let proof = try key.proof(.addNote(projectPath: rig.path, text: text), at: rig.harness.clock.now)
        for client in [nil, laptop] {
            #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: text, proof: proof), client: client)
                == [.error("that looks like a secret")])
        }
        #expect(await rig.supervisor.notes(projectPath: rig.path).isEmpty)
        // Prose about a token is not a secret.
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "The bearer token lives in the keychain"))
            == [])
    }

    @Test func memoryFailuresReadAsWhatTheyAre() {
        #expect(SupervisorService.message(for: SupervisorNotesStore.MemoryFailure.secret) == "that looks like a secret")
        #expect(SupervisorService.message(for: SupervisorNotesStore.MemoryFailure.needsReason) == "a decision needs its reason")
        #expect(SupervisorService.message(for: SupervisorNotesStore.MemoryFailure.unknownNote) == "unknown note")
    }

    @Test(.timeLimit(.minutes(1))) func aSavedNoteIsAProjectFact() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "We release on Fridays")) == [])
        let note = try #require(try SupervisorNotesStore(store: rig.harness.store).memory(projectPath: rig.path).first)
        #expect(note.kind == .fact && note.scope == .project && note.reason == nil)
    }

    @Test func theirErrorsNameTheProject() {
        let id = UUID()
        #expect(ClientMessage.addSupervisorNote(projectPath: "/p", text: "x").errorSubject
            == HostErrorSubject(request: RequestName.addSupervisorNote, path: "/p"))
        #expect(ClientMessage.deleteSupervisorNote(projectPath: "/p", id: id).errorSubject
            == HostErrorSubject(request: "deleteSupervisorNote", path: "/p", itemId: id.uuidString))
    }

    @Test(.timeLimit(.minutes(1))) func withoutASupervisorBothSayNotAvailable() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.addSupervisorNote(projectPath: h.projectPath, text: "x"))
                == [.error("supervisor not available")])
            #expect(await h.engine.handle(.deleteSupervisorNote(projectPath: h.projectPath, id: UUID()))
                == [.error("supervisor not available")])
        }
    }

    /// SEC4: a laptop whose Octopod signs no note change is told to update it, not to confirm.
    @Test(.timeLimit(.minutes(1))) func anOlderLaptopIsToldToUpdate() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let key = LaptopKey()
        let old = ClientOutbox()
        old.setPresence(.remote(key: key.raw))
        let update = [ServerMessage.error(HostEngine.oldLaptopRefusal)]
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "Keep it"), client: old) == update)
        #expect(await rig.engine.handle(.confirmNote(id: UUID()), client: old) == update)
        // A stale proof is not about the version: it says so.
        let stale = try key.proof(.confirmNote(id: UUID()), at: rig.harness.clock.now.addingTimeInterval(-PresenceGate.maxAge - 1))
        #expect(await rig.engine.handle(.confirmNote(id: UUID(), proof: stale), client: old)
            == [.error(PresenceGate.Refusal.stale.message)])
        #expect(await rig.supervisor.notes(projectPath: rig.path).isEmpty)
    }
}
