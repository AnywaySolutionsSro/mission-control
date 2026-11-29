import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// S8: the engine hands both notes messages to the supervisor; neither needs a presence proof.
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
                notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
                clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: harness.paths.root),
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

    @Test(.timeLimit(.minutes(1))) func aRemoteClientNeedsNoProofButAnUnknownProjectIsRefused() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: nil))
        let recorder = await rig.open(laptop)
        defer { recorder.stop() }
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: "Keep it"), client: laptop) == [])
        let id = try #require(await rig.supervisor.notes(projectPath: rig.path).first?.id)
        #expect(await rig.engine.handle(.addSupervisorNote(projectPath: "/nope", text: "x"), client: laptop)
            == [.error("unknown project")])
        #expect(await rig.engine.handle(.deleteSupervisorNote(projectPath: "/nope", id: id), client: laptop)
            == [.error("unknown project")])
        #expect(await rig.engine.handle(.deleteSupervisorNote(projectPath: rig.path, id: id), client: laptop) == [])
        #expect(await rig.supervisor.notes(projectPath: rig.path).isEmpty)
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
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: nil))
        for client in [nil, laptop] {
            #expect(await rig.engine.handle(.addSupervisorNote(projectPath: rig.path, text: text), client: client)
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
}
