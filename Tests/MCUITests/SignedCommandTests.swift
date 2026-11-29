import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// From a laptop with an approval key, a command that needs presence and a mode switch that
/// lets the agent do more are signed (task I3); the rest go as they are.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct SignedCommandTests {
    let sent = SentMessages()

    private func model(signer: FakePresenceSigner?, mode: PermissionMode = .rules) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.event(seq: 2, .sessionUpdated(ModeCycleTests.session(mode))))
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.plan, .rules, .acceptEdits, .bypass])))
        return model
    }

    @Test func aCommandThatNeedsPresenceIsSignedAndAReadIsNot() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let id = ModeCycleTests.id
        model.runSessionCommand(.context, sessionId: id)
        #expect(sent.all.last == .runCommand(sessionId: id, command: .context, proof: nil))
        model.runSessionCommand(.reloadPlugins, sessionId: id)
        #expect(await until { sent.all.contains { if case .runCommand(_, .reloadPlugins, .some, _) = $0 { true } else { false } } })
        #expect(signer.signed == [.command(sessionId: id, command: .reloadPlugins)])
        // Declined: nothing is sent.
        signer.declines = true
        let before = sent.all.count
        model.runSessionCommand(.reloadSkills, sessionId: id)
        #expect(await until { model.toast?.message == AppModel.presenceRefusedMessage })
        #expect(sent.all.count == before)
    }

    @Test func aWideningSwitchIsSignedAndANarrowingOneIsNot() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let id = ModeCycleTests.id
        model.setMode(.plan, sessionId: id)
        #expect(sent.all.last == .setSessionMode(sessionId: id, mode: .plan, proof: nil))
        model.apply(.event(seq: 3, .sessionUpdated(ModeCycleTests.session(.plan))))
        model.setMode(.acceptEdits, sessionId: id)
        #expect(await until { sent.all.contains { if case .setSessionMode(_, .acceptEdits, .some) = $0 { true } else { false } } })
        #expect(signer.signed == [.setMode(sessionId: id, mode: .acceptEdits)])
    }

    @Test func aDeclinedSwitchPutsTheChipBack() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = model(signer: signer)
        let id = ModeCycleTests.id
        model.setMode(.acceptEdits, sessionId: id)
        #expect(model.permissionMode(for: id) == .acceptEdits)
        #expect(await until { model.permissionMode(for: id) == .rules })
        #expect(!sent.all.contains { if case .setSessionMode = $0 { true } else { false } })
    }
}

/// A mode narrowed while a turn runs applies from the next turn: the chip says so until the
/// turn ends (task I3, from the X4 re-review).
@MainActor
@Suite(.timeLimit(.minutes(15))) struct NextTurnModeTests {
    let sent = SentMessages()

    private func session(_ mode: PermissionMode, _ status: SessionStatus) -> SessionInfo {
        let base = ModeCycleTests.session(mode)
        return SessionInfo(
            id: base.id, name: base.name, projectPath: base.projectPath, status: status, lastActivity: base.lastActivity,
            task: base.task, agent: base.agent, permissionMode: mode)
    }

    @Test func aNarrowedModeMidTurnIsMarkedUntilTheTurnEnds() throws {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [session(.acceptEdits, .working)], pending: [])))
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.plan, .rules, .acceptEdits])))
        let row = { try #require(model.sessionRows.first { $0.id == ModeCycleTests.id }) }
        model.setMode(.rules, sessionId: ModeCycleTests.id)
        #expect(model.modeAppliesNextTurn(for: try row()))
        model.apply(.event(seq: 2, .sessionUpdated(session(.rules, .working))))
        #expect(model.modeAppliesNextTurn(for: try row()))
        // Wider again: it applies at once.
        model.setMode(.acceptEdits, sessionId: ModeCycleTests.id)
        #expect(!model.modeAppliesNextTurn(for: try row()))
        model.setMode(.plan, sessionId: ModeCycleTests.id)
        #expect(model.modeAppliesNextTurn(for: try row()))
        model.apply(.event(seq: 3, .sessionUpdated(session(.plan, .idle))))
        #expect(!model.modeAppliesNextTurn(for: try row()))
        #expect(model.nextTurnModes.isEmpty)
        let views = ComposerModeViewTests()
        #expect(views.renders(ModeChip(mode: .plan, onCycle: nil, appliesNextTurn: true)))
        #expect(views.renders(Composer(
            text: .constant(""), isFocused: .constant(true), agent: .claude, permissionMode: .plan, modeAppliesNextTurn: true,
            onSend: {})))
    }
}
