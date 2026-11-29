import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// ⇧⇥ cycles the modes the session's catalog offers, optimistically; "Allow everything"
/// asks first; the model menu lists the catalog's models (spec §4.4, §8).
@MainActor
struct ModeCycleTests {
    static let id = "s-c04e"
    let sent = SentMessages()

    static func catalog(
        _ modes: [PermissionMode], sessionId: String = id, models: [AgentModelOption] = [],
        commands: [AgentCommandInfo] = []
    ) -> SessionCatalog {
        SessionCatalog(sessionId: sessionId, commands: commands, agents: [], models: models, modes: modes, mcp: [])
    }

    static func session(_ mode: PermissionMode) -> SessionInfo {
        let base = Fixtures.sessions.first { $0.id == id }!
        return SessionInfo(
            id: base.id, name: base.name, projectPath: base.projectPath, status: base.status,
            lastActivity: base.lastActivity, task: base.task, agent: base.agent, permissionMode: mode)
    }

    func makeModel(
        mode: PermissionMode = .rules, modes: [PermissionMode] = [.rules, .acceptEdits, .plan],
        clock: TestClock = TestClock()
    ) -> AppModel {
        let sent = sent
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.event(seq: 2, .sessionUpdated(Self.session(mode))))
        model.apply(.sessionCatalog(Self.catalog(modes)))
        return model
    }

    var modeMessages: [ClientMessage] {
        sent.all.filter { if case .setSessionMode = $0 { true } else { false } }
    }

    // MARK: Cycling

    @Test func shiftTabMovesToTheNextModeAndTheChipFollowsAtOnce() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages == [.setSessionMode(sessionId: Self.id, mode: .acceptEdits, proof: nil)])
        // Optimistic: the chip shows it in the same update that sent the message.
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        model.apply(.event(seq: 3, .sessionUpdated(Self.session(.acceptEdits))))
        #expect(model.modeChanges.isEmpty)
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
    }

    /// Spec §8a: the chip has moved by the time the message leaves, in the same update.
    @Test func theChipMovesBeforeTheMessageLeaves() {
        let model = makeModel()
        var shownWhenSent: PermissionMode?
        model.onSend = { _ in shownWhenSent = model.permissionMode(for: Self.id) }
        model.cycleMode(sessionId: Self.id)
        #expect(shownWhenSent == .acceptEdits)
    }

    @Test func theLastModeWrapsToTheFirst() {
        let model = makeModel(mode: .plan)
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages == [.setSessionMode(sessionId: Self.id, mode: .rules, proof: nil)])
    }

    @Test func cyclingTwiceBeforeTheHostAnswersMovesOnFromTheShownMode() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages.last == .setSessionMode(sessionId: Self.id, mode: .plan, proof: nil))
        #expect(model.permissionMode(for: Self.id) == .plan)
        // A late confirmation of the first change does not settle the second.
        model.apply(.event(seq: 3, .sessionUpdated(Self.session(.acceptEdits))))
        #expect(model.permissionMode(for: Self.id) == .plan)
    }

    @Test func aModeTheCatalogDoesNotListStartsTheCycleOver() {
        let model = makeModel(mode: .bypass, modes: [.acceptEdits, .plan])
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages == [.setSessionMode(sessionId: Self.id, mode: .acceptEdits, proof: nil)])
    }

    @Test func anErrorNamingTheSessionRevertsItsChipOnly() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        // An error that names no session reverts nothing.
        model.apply(.error("something else failed"))
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        model.apply(.error("mode change refused for \(Self.id)"))
        #expect(model.permissionMode(for: Self.id) == .rules)
        #expect(model.toast?.message == "mode change refused for \(Self.id)")
    }

    /// A switch whose confirmation was lost with the link does not stick.
    @Test func aDroppedLinkAloneRevertsTheChip() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.permissionMode(for: Self.id) == .rules)
        #expect(model.modeChanges.isEmpty)
    }

    /// The backstop for a refusal that names no session: unconfirmed after 5 s, the chip
    /// goes back (driven by the clock's tick).
    @Test func anUnconfirmedSwitchGoesBackAfterTheWindow() {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.cycleMode(sessionId: Self.id)
        model.apply(.error("refused"))
        clock.advance(AppModel.modeConfirmWindow - 1)
        model.tick()
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        clock.advance(1)
        model.tick()
        #expect(model.permissionMode(for: Self.id) == .rules)
        // A confirmed switch is settled before the window ends and stays.
        model.cycleMode(sessionId: Self.id)
        model.apply(.event(seq: 3, .sessionUpdated(Self.session(.acceptEdits))))
        clock.advance(AppModel.modeConfirmWindow)
        model.tick()
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
    }

    /// A confirmation that arrives after the backstop reverted the chip still wins: the
    /// chip shows what the host reports.
    @Test func aLateConfirmationAfterTheBackstopShowsTheNewMode() {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.cycleMode(sessionId: Self.id)
        clock.advance(AppModel.modeConfirmWindow)
        model.tick()
        #expect(model.permissionMode(for: Self.id) == .rules)
        model.apply(.event(seq: 3, .sessionUpdated(Self.session(.acceptEdits))))
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        #expect(model.modeChanges.isEmpty)
    }

    @Test func aSwitchLostWithTheLinkShowsTheHostsModeAgain() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        model.apply(.event(seq: 3, .snapshot(sessions: Fixtures.sessions.map { $0.id == Self.id ? Self.session(.rules) : $0 }, pending: [])))
        #expect(model.permissionMode(for: Self.id) == .rules)
        #expect(model.modeChanges.isEmpty)
        // A snapshot alone drops one too.
        model.cycleMode(sessionId: Self.id)
        model.apply(.event(seq: 4, .snapshot(sessions: Fixtures.sessions.map { $0.id == Self.id ? Self.session(.rules) : $0 }, pending: [])))
        #expect(model.permissionMode(for: Self.id) == .rules)
    }

    // MARK: Allow everything

    @Test func cyclingIntoBypassAsksFirstAndSendsNothing() {
        let model = makeModel(modes: [.rules, .bypass, .plan])
        model.cycleMode(sessionId: Self.id)
        #expect(model.pendingBypassConfirmation == Self.id)
        #expect(modeMessages.isEmpty)
        #expect(model.permissionMode(for: Self.id) == .rules)
        model.confirmBypass()
        #expect(modeMessages == [.setSessionMode(sessionId: Self.id, mode: .bypass, proof: nil)])
        #expect(model.pendingBypassConfirmation == nil)
        #expect(model.permissionMode(for: Self.id) == .bypass)
    }

    /// From a laptop "Allow everything" is signed (one Touch ID) and carries the proof; a
    /// declined prompt sends nothing and the chip goes back.
    @Test func allowEverythingIsProvenWhenThisMacHasAnApprovalKey() async {
        let signer = FakePresenceSigner()
        let model = makeModel(modes: [.rules, .bypass, .plan])
        model.presenceSigner = signer
        model.setMode(.bypass, sessionId: Self.id)
        model.confirmBypass()
        #expect(model.permissionMode(for: Self.id) == .bypass)
        #expect(await until { !modeMessages.isEmpty })
        guard case .setSessionMode(Self.id, .bypass, let proof?) = modeMessages.first else {
            Issue.record("not a proven switch: \(modeMessages)")
            return
        }
        #expect(!proof.signature.isEmpty)
        #expect(signer.signed == [.setMode(sessionId: Self.id, mode: .bypass)])
        // Any other mode needs no proof.
        model.apply(.event(seq: 3, .sessionUpdated(Self.session(.bypass))))
        model.setMode(.plan, sessionId: Self.id)
        #expect(modeMessages.last == .setSessionMode(sessionId: Self.id, mode: .plan, proof: nil))
        #expect(signer.signed.count == 1)
    }

    @Test func aDeclinedProofSendsNoSwitchAndPutsTheChipBack() async {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = makeModel(modes: [.rules, .bypass])
        model.presenceSigner = signer
        model.setMode(.bypass, sessionId: Self.id)
        model.confirmBypass()
        #expect(await until { model.modeChanges.isEmpty && signer.signed.count == 1 })
        #expect(modeMessages.isEmpty)
        #expect(model.permissionMode(for: Self.id) == .rules)
    }

    @Test func shiftTabAgainSkipsBypassAndCancelKeepsTheMode() {
        let model = makeModel(modes: [.rules, .bypass, .plan])
        model.cycleMode(sessionId: Self.id)
        model.cycleMode(sessionId: Self.id)
        #expect(model.pendingBypassConfirmation == nil)
        #expect(modeMessages == [.setSessionMode(sessionId: Self.id, mode: .plan, proof: nil)])
        model.setMode(.bypass, sessionId: Self.id)
        #expect(model.pendingBypassConfirmation == Self.id)
        model.cancelBypass()
        #expect(model.pendingBypassConfirmation == nil)
        model.confirmBypass()
        #expect(modeMessages.count == 1)
    }

    @Test func aConfirmationGoesWithItsSession() {
        let model = makeModel(modes: [.rules, .bypass])
        model.cycleMode(sessionId: Self.id)
        model.apply(.event(seq: 3, .sessionRemoved(id: Self.id)))
        #expect(model.pendingBypassConfirmation == nil)
        model.confirmBypass()
        #expect(modeMessages.isEmpty)
    }

    // MARK: Refusals

    @Test func withoutACatalogOrALinkNothingIsSent() {
        let model = makeModel()
        model.cycleMode(sessionId: "s-7f3a")
        model.setMode(.plan, sessionId: "s-unknown")
        model.setMode(.bypass, sessionId: "s-7f3a")
        model.setMode(.rules, sessionId: Self.id)
        model.apply(.reconnecting(attempt: 1))
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages.isEmpty)
        #expect(model.pendingBypassConfirmation == nil)
        #expect(!model.canCycleMode(sessionId: Self.id))
        model.apply(.connected)
        #expect(model.canCycleMode(sessionId: Self.id))
        #expect(!model.canCycleMode(sessionId: "s-7f3a"))
    }

    @Test func aModeTheCatalogDoesNotOfferIsRefused() {
        let model = makeModel(modes: [.rules, .acceptEdits])
        model.setMode(.plan, sessionId: Self.id)
        #expect(modeMessages.isEmpty)
        model.apply(.sessionCatalog(Self.catalog([.rules])))
        model.cycleMode(sessionId: Self.id)
        #expect(modeMessages.isEmpty)
        #expect(!model.canCycleMode(sessionId: Self.id))
    }

    // MARK: Catalog

    @Test func aCatalogForAnUnknownSessionIsDroppedAndOneOfAGoneSessionGoes() {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog([.rules], sessionId: "s-nope")))
        #expect(model.catalog(for: "s-nope") == nil)
        #expect(model.catalog(for: Self.id)?.modes == [.rules, .acceptEdits, .plan])
        model.apply(.event(seq: 3, .sessionRemoved(id: Self.id)))
        #expect(model.catalog(for: Self.id) == nil)
    }

    @Test func aHugeCatalogIsBounded() {
        let commands = (0..<(SessionCatalogStore.Limits.commands + 50)).map { n in
            AgentCommandInfo(
                name: "c\(n)", summary: "", argumentHint: nil, aliases: [], source: .custom, route: .passthrough,
                changesUserConfig: false)
        }
        let models = (0..<(SessionCatalogStore.Limits.models + 5)).map {
            AgentModelOption(id: "m\($0)", label: "M\($0)", efforts: [], defaultEffort: nil)
        }
        let big = SessionCatalog(
            sessionId: Self.id, commands: commands, agents: Array(repeating: "a", count: SessionCatalogStore.Limits.agents + 1),
            models: models, modes: [.rules],
            mcp: Array(repeating: McpServerInfo(name: "x", state: .connected, toolCount: 1), count: SessionCatalogStore.Limits.mcp + 1))
        let store = SessionCatalogStore().applying(big)
        let kept = store.catalog(for: Self.id)
        #expect(kept?.commands.count == SessionCatalogStore.Limits.commands)
        #expect(kept?.models.count == SessionCatalogStore.Limits.models)
        #expect(kept?.agents.count == SessionCatalogStore.Limits.agents)
        #expect(kept?.mcp.count == SessionCatalogStore.Limits.mcp)
        #expect(store.keeping { $0 != Self.id }.catalog(for: Self.id) == nil)
    }

    @Test func theModelMenuListsTheCatalogsModelsAndTheCurrentOnesEfforts() throws {
        let model = makeModel()
        let row = try #require(model.sessionRows.first { $0.id == Self.id })
        let plain = model.menuChoices(for: row)
        #expect(plain.lifecycle == model.lifecycle(for: row))
        #expect(!plain.modelsFromCatalog && !plain.effortsFromCatalog)
        let options = [
            AgentModelOption(id: "claude-opus-5-5", label: "Opus", efforts: ["low", "high"], defaultEffort: "high"),
            AgentModelOption(id: "claude-sonnet-5-5", label: "Sonnet", efforts: [], defaultEffort: nil),
        ]
        model.apply(.sessionCatalog(Self.catalog([.rules], models: options)))
        // No current model known: the catalog's rows, the agent's efforts.
        let unknown = model.menuChoices(for: row)
        #expect(unknown.lifecycle.models == options)
        #expect(unknown.modelsFromCatalog && !unknown.effortsFromCatalog)
        // Known by its label: checked by its catalog id, with that model's efforts.
        lifecycle(model, model: "opus")
        let byLabel = model.menuChoices(for: row)
        #expect(byLabel.lifecycle.model == "claude-opus-5-5")
        #expect(byLabel.lifecycle.efforts == ["low", "high"])
        #expect(byLabel.effortsFromCatalog)
        lifecycle(model, model: "claude-sonnet-5-5")
        #expect(model.menuChoices(for: row).lifecycle.model == "claude-sonnet-5-5")
        lifecycle(model, model: "haiku")
        #expect(model.menuChoices(for: row).lifecycle.model == "haiku")
        #expect(!model.menuChoices(for: row).effortsFromCatalog)
    }

    func lifecycle(_ model: AppModel, model name: String) {
        model.apply(.sessionLifecycle(SessionLifecycleState(
            sessionId: Self.id, needsLogin: false, model: name, effort: nil, restartAvailable: false, busy: false)))
    }
}

/// The edges of the mode switch and the catalog.
@MainActor
struct ModeCycleEdgeTests {
    let base = ModeCycleTests()

    @Test func aYesAfterTheLinkWentSendsNothing() {
        let model = base.makeModel(modes: [.rules, .bypass])
        model.cycleMode(sessionId: ModeCycleTests.id)
        // An unrelated update keeps the question open.
        model.apply(.event(seq: 3, .sessionUpdated(ModeCycleTests.session(.rules))))
        #expect(model.pendingBypassConfirmation == ModeCycleTests.id)
        model.apply(.reconnecting(attempt: 1))
        model.confirmBypass()
        #expect(base.modeMessages.isEmpty)
        #expect(model.pendingBypassConfirmation == nil)
    }

    @Test func aCatalogsStringsAreBounded() throws {
        let long = String(repeating: "x", count: 5_000)
        let command = { (name: String, route: AgentCommandInfo.Route) in
            AgentCommandInfo(
                name: name, summary: long, argumentHint: long, aliases: [long, "ok"] + Array(repeating: "a", count: 20),
                source: .custom, route: route, changesUserConfig: false)
        }
        let catalog = SessionCatalog(
            sessionId: ModeCycleTests.id,
            commands: [command(long, .passthrough), command("fine", .terminal(reason: long)), command("plain", .passthrough)],
            agents: [long, "explorer"],
            models: [
                AgentModelOption(id: long, label: "x", efforts: [], defaultEffort: nil),
                AgentModelOption(id: "m", label: long, efforts: [long, "high"] + Array(repeating: "e", count: 20), defaultEffort: long),
                AgentModelOption(id: "n", label: "N", efforts: ["low"], defaultEffort: "low"),
            ],
            modes: [.rules], mcp: [McpServerInfo(name: long, state: .connected, toolCount: 1), McpServerInfo(name: "git", state: .failed, toolCount: nil)])
        let kept = try #require(SessionCatalogStore().applying(catalog).catalog(for: ModeCycleTests.id))
        #expect(kept.commands.map(\.name) == ["fine", "plain"])
        #expect(kept.commands[0].summary.count == SessionCatalogStore.Text.summary)
        #expect(kept.commands[0].argumentHint?.count == SessionCatalogStore.Text.hint)
        #expect(kept.commands[0].aliases.count == SessionCatalogStore.Text.aliases && kept.commands[0].aliases.first == "ok")
        #expect(kept.commands[0].route == .terminal(reason: String(long.prefix(SessionCatalogStore.Text.summary))))
        #expect(kept.commands[1].route == .passthrough)
        #expect(kept.agents == ["explorer"])
        #expect(kept.models.map(\.id) == ["m", "n"])
        #expect(kept.models[0].label.count == SessionCatalogStore.Text.name)
        #expect(kept.models[0].efforts.count == SessionCatalogStore.Text.efforts && kept.models[0].efforts.first == "high")
        #expect(kept.models[0].defaultEffort == nil)
        #expect(kept.models[1].defaultEffort == "low")
        #expect(kept.mcp.map(\.name) == ["git"])
    }

    @Test func aCatalogListsEachModeOnceInItsOrder() {
        let store = SessionCatalogStore().applying(ModeCycleTests.catalog([.plan, .rules, .plan, .acceptEdits, .rules]))
        #expect(store.catalog(for: ModeCycleTests.id)?.modes == [.plan, .rules, .acceptEdits])
    }

    @Test func theChipShowsTheSwitchInFlight() throws {
        let model = base.makeModel()
        let row = try #require(model.sessionRows.first { $0.id == ModeCycleTests.id })
        #expect(model.chipMode(for: row) == .rules)
        model.cycleMode(sessionId: ModeCycleTests.id)
        #expect(model.chipMode(for: row) == .acceptEdits)
        #expect(model.permissionMode(for: "s-unknown") == nil)
    }
}

/// The composer's side of modes and models: ⇧⇥, the mode chip, "Allow everything?" and the
/// catalog's model menu.
@MainActor
struct ComposerModeViewTests {
    let base = ModeCycleTests()

    func renders(_ view: some View, size: CGSize = CGSize(width: 900, height: 600)) -> Bool {
        renderPNG(NSHostingController(rootView: view), size: size) != nil
    }

    func composer(enabled: Bool = true, onCycleMode: (() -> Void)?) -> Composer {
        Composer(
            text: .constant(""), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
            disabledReason: enabled ? nil : Composer.disconnected, onCycleMode: onCycleMode, onSend: {})
    }

    /// ⇧⇥ always belongs to the session composer: it cycles when there is a mode to cycle,
    /// and otherwise does nothing (focus never leaves).
    @Test func shiftTabIsAlwaysTheModeKeyInTheComposer() {
        var cycled = 0
        #expect(composer { cycled += 1 }.handleKey(.previous))
        #expect(cycled == 1)
        #expect(!composer { cycled += 1 }.handleKey(.next))
        #expect(composer(enabled: false) { cycled += 1 }.handleKey(.previous))
        #expect(composer(onCycleMode: nil).handleKey(.previous))
        #expect(cycled == 1)
        #expect(Composer.sendHelp(.codex).contains("while Codex works"))
    }

    @Test func theSessionViewWiresModesAndModels() throws {
        let model = base.makeModel(modes: [.rules, .bypass, .plan])
        let options = [AgentModelOption(id: "opus", label: "Opus 5.5", efforts: [], defaultEffort: nil)]
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass, .plan], models: options)))
        model.show(.sessions)
        model.select(session: ModeCycleTests.id)
        let row = try #require(model.selectedSession)
        let view = SessionView(model: model, session: row, host: nil)
        #expect(view.bypassConfirmation == nil)
        let cycle = try #require(view.cycleMode)
        cycle()
        let confirmation = try #require(view.bypassConfirmation)
        #expect(renders(view))
        confirmation.cancel()
        #expect(model.pendingBypassConfirmation == nil)
        cycle()
        try #require(view.bypassConfirmation).confirm()
        #expect(base.modeMessages == [.setSessionMode(sessionId: ModeCycleTests.id, mode: .bypass, proof: nil)])
        let other = try #require(model.sessionRows.first { $0.id == "s-7f3a" })
        #expect(SessionView(model: model, session: other, host: nil).cycleMode == nil)
    }

    @Test func theModelMenuSaysACatalogModelAppliesAtOnce() {
        let lifecycle = SessionLifecycleModel(
            agent: .claude, modelLabel: "Opus", model: "opus", effort: "high", models: [], efforts: ["low", "high"],
            pending: nil, isBusy: false, restartAvailable: false, needsLogin: false, isSettled: true, isKnown: true)
        #expect(ComposerMenuPanel.note(.model, lifecycle, modelsFromCatalog: true) == ComposerMenuPanel.appliesAtOnce)
        // Efforts apply at once only when they are the catalog model's own.
        #expect(ComposerMenuPanel.note(.effort, lifecycle, modelsFromCatalog: true) != ComposerMenuPanel.appliesAtOnce)
        #expect(ComposerMenuPanel.note(.effort, lifecycle, effortsFromCatalog: true) == ComposerMenuPanel.appliesAtOnce)
        #expect(ComposerMenuPanel.note(.agent, lifecycle, modelsFromCatalog: true, effortsFromCatalog: true)
            != ComposerMenuPanel.appliesAtOnce)
        let actions = ComposerMenuActions(toggle: { _ in }, chooseModel: { _ in }, chooseEffort: { _ in }, restart: {}, signIn: {})
        #expect(renders(ComposerMenuPanel(
            menu: .effort, lifecycle: lifecycle, actions: actions, modelsFromCatalog: true, effortsFromCatalog: true)))
    }

    @Test func aSubagentShowsItsNewestStepsAndCountsTheRest() {
        let call = { (id: String) in ToolCallRow(ToolCall(toolUseId: id, name: "Read", summary: id, status: .succeeded)) }
        let children = (0..<(ToolStrip.childLimit + 2)).map { call("c\($0)") }
        let parent = ToolCallRow(ToolCall(toolUseId: "p", name: "Task", summary: "Explore", status: .running), children: children)
        let runs = ToolStripRun.runs([call("a"), parent, call("b"), call("c")])
        #expect(runs == [.flow(id: "a", calls: [call("a")]), .nested(parent), .flow(id: "b", calls: [call("b"), call("c")])])
        #expect(runs.map(\.id) == ["a", "p", "b"])
        #expect(ToolStripRun.runs([parent]) == [.nested(parent)])
        #expect(ToolStrip.hiddenText(1) == "1 earlier step")
        #expect(ToolStrip.hiddenText(2) == "2 earlier steps")
        #expect(renders(ToolStrip(calls: [parent], highlightsFailures: false)))
    }
}
