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
                projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), http: FakeHTTP(),
                clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
            self.harness = harness
            self.supervisor = supervisor
            engine = HostEngine(
                store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
                clock: { harness.clock.now }, supervisor: supervisor, git: .none(hostRoot: harness.paths.root), review: .none)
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

    @Test(.timeLimit(.minutes(1))) func withoutASupervisorBothSayNotAvailable() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.addSupervisorNote(projectPath: h.projectPath, text: "x"))
                == [.error("supervisor not available")])
            #expect(await h.engine.handle(.deleteSupervisorNote(projectPath: h.projectPath, id: UUID()))
                == [.error("supervisor not available")])
        }
    }
}
