import Foundation
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// SEC1: with a host that announces `boundPresence`, a laptop signs note changes, a start
/// bound to what runs, and an attach to a Studio terminal, each for exactly that action.
@MainActor
@Suite(.timeLimit(.minutes(15)), .testWindows)
struct BoundPresenceClientTests {
    typealias P = SupervisorPageFixtures
    typealias F = ProjectFixtures

    func memoryPage(_ signer: FakePresenceSigner) -> (AppModel, SentMessages) {
        let (model, sent) = P.page(features: P.features.union([.boundPresence]))
        model.presenceSigner = signer
        model.chooseSupervisorTab(.memory)
        model.openMemory()
        sent.clear()
        return (model, sent)
    }

    @Test func memoryChangesAreSignedForTheNoteAndItsText() async throws {
        let signer = FakePresenceSigner()
        let (model, sent) = memoryPage(signer)
        let stale = try #require(model.memoryNotes.first { $0.id == P.notes[2].id })
        model.confirmNote(stale)
        await confirmed(model)
        #expect(signer.signed == [.confirmNote(id: stale.id)])
        #expect(sent.all.count == 1)
        guard case .confirmNote(stale.id, .some)? = sent.all.first else { Issue.record("not signed"); return }
        // Declined: the note may be confirmed again, and nothing went.
        signer.declines = true
        model.supervisorPage.memory.confirming = []
        model.confirmNote(stale)
        await confirmed(model)
        #expect(model.supervisorPage.memory.confirming.isEmpty && sent.all.count == 1)
        // An edit: declined, the note is not left saving.
        let fresh = try #require(model.memoryNotes.first)
        model.beginEditNote(fresh)
        model.updateNoteEditor("Brand new words")
        model.commitNoteEditor()
        await confirmed(model)
        #expect(signer.signed.last == .editNote(id: fresh.id, text: "Brand new words"))
        #expect(model.supervisorPage.memory.saving.isEmpty && sent.all.count == 1)
        signer.declines = false
        model.beginEditNote(fresh)
        model.updateNoteEditor("Brand new words")
        model.commitNoteEditor()
        await confirmed(model)
        guard case .editNote(fresh.id, "Brand new words", .some)? = sent.all.last else { Issue.record("edit not signed"); return }
        // A delete, declined and then confirmed.
        signer.declines = true
        model.sendNoteDeletion(fresh)
        await confirmed(model)
        #expect(signer.signed.last == .deleteNote(projectPath: fresh.scopePath, id: fresh.id))
        #expect(model.supervisorPage.memory.deleting.isEmpty)
        signer.declines = false
        model.sendNoteDeletion(fresh)
        await confirmed(model)
        guard case .deleteSupervisorNote(fresh.scopePath, fresh.id, .some)? = sent.all.last else { Issue.record("delete not signed"); return }
    }

    @Test func projectNotesAreSignedAndADeclineLetsTheNoteBeSentAgain() async throws {
        let signer = FakePresenceSigner()
        let model = Models.projectPage(state: F.state(ideas: [], thread: []))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(hostFeatures: [.boundPresence])
        signer.declines = true
        model.addNote("We release on Fridays")
        await confirmed(model)
        #expect(sent.all.isEmpty)
        #expect(model.projectPage?.noteBlock("We release on Fridays") == nil)
        signer.declines = false
        model.addNote("We release on Fridays")
        await confirmed(model)
        #expect(signer.signed.last == .addNote(projectPath: F.path, text: "We release on Fridays"))
        guard case .addSupervisorNote(F.path, "We release on Fridays", .some)? = sent.all.last else { Issue.record("not signed"); return }
        let note = SupervisorNote(id: Fixtures.id(801), projectPath: F.path, text: "Keep it", createdAt: Fixtures.ago(3_600))
        model.apply(.projectState(F.state(ideas: [], thread: [], notes: [note])))
        model.deleteNote(note.id)
        await confirmed(model)
        #expect(signer.signed.last == .deleteNote(projectPath: F.path, id: note.id))
        guard case .deleteSupervisorNote(F.path, note.id, .some)? = sent.all.last else { Issue.record("delete not signed"); return }
    }

    @Test func aStartIsBoundToItsAgentPromptAndConversation() async {
        let signer = FakePresenceSigner()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(hostFeatures: [.boundPresence])
        model.startSession(projectPath: "/p", prompt: " Fix it ", permissionMode: .bypass, agent: .codex)
        model.resume(projectPath: "/p", agent: .claude, conversationId: "c1", mode: .acceptEdits)
        await confirmed(model)
        #expect(signer.signed == [
            .start(projectPath: "/p", mode: .bypass, agent: .codex, prompt: "Fix it", conversationId: nil),
            .start(projectPath: "/p", mode: .acceptEdits, agent: .claude, prompt: nil, conversationId: "c1"),
        ])
    }

    @Test func theTerminalProofIsAskedOnlyOfAHostThatChecksIt() async {
        let signer = FakePresenceSigner()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.presenceSigner = signer
        #expect(await model.terminalProof(window: "login-claude") == .notNeeded)
        model.apply(hostFeatures: [.boundPresence])
        guard case .proof(let proof) = await model.terminalProof(window: "login-claude") else { Issue.record("no proof"); return }
        #expect(signer.signed == [.attach(window: "login-claude")])
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        signer.declines = true
        #expect(await model.terminalProof(window: "login-claude") == .refused(AppModel.presenceRefusedMessage))
        signer.hasKey = false
        #expect(await model.terminalProof(window: "login-claude") == .refused(AppModel.attachNoKeyMessage))
        #expect(AppModel.attachReason("demo-1") == "type into the Studio terminal “demo-1”")
    }

    @Test func theWindowsTerminalProverAsksTheModelForTheAttachProof() async {
        let signer = FakePresenceSigner()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.presenceSigner = signer
        let prover = TerminalProver.proving(with: model)
        #expect(await prover.prove("login-claude") == .notNeeded)
        model.apply(hostFeatures: [.boundPresence])
        guard case .proof = await prover.prove("login-claude") else { Issue.record("no proof"); return }
        #expect(signer.signed == [.attach(window: "login-claude")])
    }

    static let system = TerminalSystem.fake(variables: ["PATH": "/usr/bin"], executables: ["/opt/homebrew/bin/tmux"])
    static let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data([1, 2, 3]))

    @Test func theAppsKeyAttachesWithTheRelaysProvenCommand() throws {
        let host = try #require(HostAddress("studio"))
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let proven = try TerminalCommand.attach(
            sessionName: "demo-1", host: host, system: Self.system, access: .app(identity), proof: Self.proof).get()
        #expect(proven.arguments.last == "attach demo-1 1800000000 AQID")
        // Without a proof (an older Studio), and with the user's own key, the tmux command.
        let old = try TerminalCommand.attach(sessionName: "demo-1", host: host, system: Self.system, access: .app(identity)).get()
        #expect(old.arguments.last?.hasSuffix("tmux -L mission-control attach -t '=demo-1'") == true)
        let personal = try TerminalCommand.attach(sessionName: "demo-1", host: host, system: Self.system, proof: Self.proof).get()
        #expect(personal.arguments.last?.hasSuffix("tmux -L mission-control attach -t '=demo-1'") == true)
    }

    private func render(_ answer: TerminalProof, identity: SSHIdentity) async -> LaunchRecorder {
        let recorder = LaunchRecorder()
        let pane = TerminalPane(sessionName: "demo-1", host: HostAddress("studio"))
            .environment(\.terminalLauncher, recorder.launcher)
            .environment(\.terminalSystem, Self.system)
            .environment(\.terminalAccess, .app(identity))
            .environment(\.terminalProver, TerminalProver { _ in answer })
            .frame(width: 400, height: 200)
        let controller = NSHostingController(rootView: pane)
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        for _ in 0..<50 where recorder.commands.isEmpty {
            controller.view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
        return recorder
    }

    @Test func thePaneAttachesOnlyOnceTheProofIsThere() async throws {
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        #expect(await render(.proof(Self.proof), identity: identity).commands.first?.arguments.last == "attach demo-1 1800000000 AQID")
        #expect(await render(.notNeeded, identity: identity).commands.first?.arguments.last?.hasSuffix("'=demo-1'") == true)
        #expect(await render(.refused("no"), identity: identity).commands.isEmpty)
    }

    /// SEC4: the start proof signs the checkout, model and effort as they are sent.
    @Test func aStartSignsItsCheckoutModelAndEffort() async {
        let signer = FakePresenceSigner()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(hostFeatures: [.boundPresence])
        model.startSession(projectPath: "/p", prompt: nil, permissionMode: .bypass, model: "opus", effort: "high", isolation: .worktree)
        model.startSession(projectPath: "/p", prompt: nil, permissionMode: .bypass, isolation: .sameCheckout)
        await confirmed(model)
        #expect(signer.signed == [
            .start(projectPath: "/p", mode: .bypass, agent: .claude, prompt: nil, conversationId: nil, isolation: .worktree, model: "opus", effort: "high"),
            .start(projectPath: "/p", mode: .bypass, agent: .claude, prompt: nil, conversationId: nil),
        ])
        #expect(ClientFeature.current.contains(.boundPresence))
        // A prompt that needs Touch ID signs them too.
        model.startSession(
            projectPath: "/p", prompt: "read @/etc/hosts", permissionMode: .rules, model: "opus", effort: "high", isolation: .worktree)
        await confirmed(model)
        #expect(signer.signed.last == .startPrompt(
            projectPath: "/p", mode: .rules, prompt: "read @/etc/hosts", isolation: .worktree, model: "opus", effort: "high"))
    }

    /// SEC4: a terminal shown again never reuses the proof its first attach spent.
    @Test func aTerminalShownAgainAsksForANewProof() async throws {
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let recorder = LaunchRecorder()
        final class Count { var value = 0 }
        let count = Count()
        let pane = TerminalPane(sessionName: "demo-1", host: HostAddress("studio"))
            .environment(\.terminalLauncher, recorder.launcher)
            .environment(\.terminalSystem, Self.system)
            .environment(\.terminalAccess, .app(identity))
            .environment(\.terminalProver, TerminalProver { _ in
                count.value += 1
                return .proof(PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data([UInt8(count.value)])))
            })
            .frame(width: 400, height: 200)
        let controller = NSHostingController(rootView: pane)
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        func settle(_ launches: Int) async {
            for _ in 0..<100 where recorder.commands.count < launches {
                controller.view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        window.orderFront(nil)
        await settle(1)
        #expect(recorder.commands.map { $0.arguments.last } == ["attach demo-1 1800000000 AQ"])
        // Off the screen and back: a new proof, a new attach.
        window.contentViewController = nil
        try? await Task.sleep(for: .milliseconds(100))
        window.contentViewController = controller
        await settle(2)
        #expect(recorder.commands.map { $0.arguments.last } == ["attach demo-1 1800000000 AQ", "attach demo-1 1800000000 Ag"])
        #expect(count.value == 2)
        window.close()
    }
}
