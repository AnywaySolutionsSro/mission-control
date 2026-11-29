import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U11: the Agents view by keyboard. ⌘⇧A opens it from the session, ↑/↓ and `j`/`k` move,
/// Return opens, `x` stops, ⌃X ⌃K stops all after one confirmation, Escape closes and
/// focus goes back where it was. Nothing local waits for the host.
@MainActor
struct AgentsKeyboardTests {
    typealias F = AgentsFixtures
    let sent = SentMessages()

    static let openKey = KeyInput(key: "a", modifiers: [.command, .shift])
    static let ctrlX = KeyInput(key: "x", modifiers: .control)
    static let ctrlK = KeyInput(key: "k", modifiers: .control)

    func opened(clock: TestClock = TestClock(), sessions: [SessionInfo]? = nil) -> AppModel {
        let model = F.model(sessions: sessions ?? [F.session(tasks: [F.shell])], sent: sent, clock: clock)
        model.focusComposer()
        #expect(model.handle(Self.openKey))
        return model
    }

    // MARK: Open and close

    @Test func commandShiftAOpensTheViewFromTheComposerAndEscapeGivesFocusBack() {
        let model = opened()
        #expect(model.agentsView.open?.sessionId == F.claudeId)
        #expect(model.focus.current == .transient(.agents))
        #expect(!model.isComposerFocused)
        // The first running subagent is highlighted.
        #expect(model.selectedAgentRow?.id == "call:t2")
        #expect(model.handle(.escape))
        #expect(model.agentsView.open == nil)
        #expect(model.focus.current == .composer(sessionId: F.claudeId))
        #expect(model.isComposerFocused)
        #expect(sent.all.isEmpty)
    }

    @Test func escapeReturnsFocusToTheConversationWhenItCameFromThere() {
        let model = F.model(sent: sent)
        #expect(model.perform(.focusConversation))
        #expect(model.perform(.openAgents, isCommandChord: true))
        #expect(model.focus.current == .transient(.agents))
        #expect(model.perform(.cancel))
        #expect(model.focus.current == .conversation(sessionId: F.claudeId))
    }

    @Test func theKeyAgainClosesItAndAClickOnTheBackdropToo() {
        let model = opened()
        #expect(model.handle(Self.openKey))
        #expect(model.agentsView.open == nil)
        #expect(model.commandBackdrop?.lingering == true)
        #expect(model.toggleAgents())
        model.tapBackdrop()
        #expect(model.agentsView.open == nil)
    }

    @Test func itOpensOnlyOverALiveShownSessionAndClosesWithTheSelection() {
        let model = F.model(sent: sent)
        model.show(.inbox)
        #expect(!model.toggleAgents())
        model.show(.sessions)
        model.select(session: F.claudeId)
        #expect(model.toggleAgents())
        model.show(.inbox)
        #expect(model.agentsView.open == nil)
    }

    @Test func thePaletteClosesWhenItOpensAndItsAgentsRowOpensIt() {
        let model = F.model(sent: sent)
        #expect(model.togglePalette())
        #expect(model.toggleAgents())
        #expect(model.palette == nil)
        // And the other way round: ⌘K takes the view's place.
        #expect(model.handle(KeyInput(key: "k", modifiers: .command)))
        #expect(model.agentsView.open == nil && model.palette != nil)
        #expect(model.focus.current == .transient(.palette))
        model.closePalette()
        #expect(model.toggleAgents())
        model.closeAgents()
        model.togglePalette()
        model.setPaletteQuery("agents")
        let index = model.palette?.rows.firstIndex { $0.id == CommandPalette.agentsRow.id }
        #expect(index != nil)
        #expect(model.palette?.rows[index ?? 0].keyHint == "⇧⌘A")
        #expect(model.palette?.rows.first { $0.title == "/agents" }?.keyHint == nil)
        model.choosePaletteRow(at: index)
        #expect(model.agentsView.open?.sessionId == F.claudeId)
        #expect(model.focus.current == .transient(.agents))
    }

    @Test(.timeLimit(.minutes(1)))
    func theMenuCommandOpensTheViewAndCommandShiftAIsItsKey() async throws {
        #expect(KeyMap.intent(for: Self.openKey) == .openAgents)
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let model = SwitchFixtures.model()
        let shell = AppShell(environment: rig.environment(), model: model)
        model.openLiveView(sessionId: "s-a111")
        CommandActions(shell: shell).openAgents()
        #expect(model.agentsView.open?.sessionId == "s-a111")
        await shell.shutdown()
    }

    // MARK: Moving

    @Test func arrowsAndJKMoveAndStopAtTheEnds() {
        let model = opened()
        #expect(model.handle(.down))
        #expect(model.selectedAgentRow?.id == "task:bk2wftbu9")
        #expect(model.handle(.character("j")))
        #expect(model.selectedAgentRow?.id == "task:bk2wftbu9")
        #expect(model.handle(.character("k")))
        #expect(model.handle(.up))
        #expect(model.handle(.up))
        #expect(model.handle(.up))
        #expect(model.selectedAgentRow?.id == "main")
        // A highlighted row that went falls back to the first.
        model.agentsView.open?.selectedId = "call:gone"
        #expect(model.selectedAgentRow?.id == "main")
    }

    @Test func jAndXDoNothingInOtherTransients() {
        #expect(KeyRouter.intent(
            for: .character("j"), focus: .transient(.shortcuts), context: KeyContext(), lastEscapeAt: nil, now: Fixtures.now) == nil)
        #expect(KeyRouter.intent(
            for: .character("x"), focus: .transient(.rewind), context: KeyContext(), lastEscapeAt: nil, now: Fixtures.now) == nil)
        #expect(KeyRouter.intent(
            for: Self.ctrlX, focus: .transient(.palette), context: KeyContext(), lastEscapeAt: nil, now: Fixtures.now) == nil)
        #expect(KeyRouter.intent(
            for: Self.ctrlX, focus: .transient(.agents), context: KeyContext(), lastEscapeAt: nil, now: Fixtures.now) == .armStopAll)
        // Outside the view the keys are not the view's.
        let model = F.model(sent: sent)
        #expect(!model.perform(.stopAgent))
        #expect(!model.perform(.armStopAll))
        #expect(!model.perform(.stopAllAgents))
        #expect(!model.perform(.confirm))
    }

    // MARK: Opening

    @Test func returnOnASubagentOpensItsStripAndPutsTheCursorOnIt() {
        let model = opened()
        let store = model.timelines[F.claudeId]!
        // `t2` joined the strip `t1` started.
        #expect(model.selectedAgentRow?.opening == .capsule(stripId: "t1", itemId: "t2"))
        #expect(!model.stripExpansion(for: store).isExpanded("t1"))
        #expect(model.handle(.return))
        #expect(model.agentsView.open == nil)
        #expect(model.stripExpansion(for: store).isExpanded("t1"))
        #expect(model.activeTurnCursor == "t1")
        #expect(model.focus.current == .conversation(sessionId: F.claudeId))
        #expect(sent.all.isEmpty)
    }

    @Test func anOpenStripStaysOpenAndAStripAboveTheWindowIsRevealed() {
        let items = [F.task("t0", "Oldest")]
            + (0..<450).map { TimelineItem(id: "m\($0)", at: Fixtures.now, kind: .assistantText(text: "line \($0)")) }
        let model = F.model(items: items, sent: sent)
        let store = model.timelines[F.claudeId]!
        #expect(!store.visibleRows.contains { $0.id == "t0" })
        model.toggleToolStrip("t0", in: F.claudeId)
        #expect(model.toggleAgents())
        model.agentsView.open?.selectedId = "call:t0"
        #expect(model.handle(.return))
        #expect(store.visibleRows.contains { $0.id == "t0" })
        #expect(model.stripExpansion(for: store).isExpanded("t0"))
        #expect(model.activeTurnCursor == "t0")
    }

    @Test func withoutTheViewOpenItsActionsDoNothing() {
        let model = F.model(sent: sent)
        let row = model.agentRows(for: F.claudeId)[2]
        #expect(model.selectedAgentRow == nil)
        model.closeAgents()
        model.stopAgent(row)
        model.openAgent(row)
        #expect(sent.all.isEmpty && model.agentsView.open == nil)
        // A conversation not held: the view only closes.
        #expect(model.toggleAgents())
        model.timelines[F.claudeId] = nil
        model.openAgent(row)
        #expect(model.agentsView.open == nil && model.turnCursorId == nil)
    }

    @Test func aSubagentWhoseStripIsGoneOnlyClosesTheView() {
        let model = opened()
        let row = model.agentRows(for: F.claudeId)[2]
        model.apply(.timeline(sessionId: F.claudeId, items: [], reset: true))
        model.openAgent(row)
        #expect(model.agentsView.open == nil)
        #expect(model.turnCursorId == nil)
    }

    @Test func returnOnATaskAsksForItsOutputAndOnTheMainAgentJumpsToLatest() {
        let model = opened()
        model.agentsView.open?.selectedId = "task:bk2wftbu9"
        #expect(model.handle(.return))
        #expect(sent.commands == [.taskOutput(id: "bk2wftbu9")])
        #expect(model.toggleAgents())
        model.agentsView.open?.selectedId = "main"
        model.turnCursorId = "a1"
        #expect(model.handle(.return))
        #expect(model.agentsView.open == nil)
        #expect(model.turnCursorId == nil)
    }

    @Test func aCodexTaskHasNothingToOpenAndOfflineNothingIsAsked() {
        let codex = F.model(
            sessions: [F.session(F.codexId, tasks: [F.shell], agent: .codex)], shown: F.codexId, items: [], sent: sent)
        #expect(codex.toggleAgents())
        codex.agentsView.open?.selectedId = "task:bk2wftbu9"
        #expect(codex.handle(.return))
        #expect(codex.agentsView.open != nil)
        let model = opened()
        model.agentsView.open?.selectedId = "task:bk2wftbu9"
        model.apply(.reconnecting(attempt: 1))
        model.openAgent(model.selectedAgentRow!)
        #expect(sent.commands.isEmpty)
        model.openAgent(model.agentRows(for: F.claudeId)[0])
    }

    // MARK: Stopping

    @Test func xStopsABackgroundTaskThroughTheDriver() {
        let model = opened()
        model.agentsView.open?.selectedId = "task:bk2wftbu9"
        #expect(model.handle(.character("x")))
        #expect(sent.commands == [.stopTask(id: "bk2wftbu9")])
        #expect(model.selectedAgentRow?.noteText == "Stopping…")
        // Stopping already: a second `x` sends nothing more.
        #expect(model.handle(.character("x")))
        #expect(sent.commands.count == 1)
    }

    @Test func xOnASubagentInterruptsTheTurnAndSaysSo() {
        let model = opened()
        let row = model.selectedAgentRow!
        #expect(row.stop == .interrupt && row.stopLabel == "Interrupt turn")
        #expect(model.handle(.character("x")))
        #expect(sent.interrupts == 1)
        #expect(sent.commands.isEmpty)
    }

    @Test func aFinishedSubagentHasNothingToStop() {
        let model = opened()
        model.agentsView.open?.selectedId = "call:t1"
        #expect(model.selectedAgentRow?.stopLabel == nil)
        #expect(model.handle(.character("x")))
        #expect(sent.all.isEmpty)
    }

    @Test func controlXControlKAsksOnceThenStopsEverything() {
        let model = opened(sessions: [F.session(tasks: [F.shell, F.reviewer])])
        #expect(model.handle(Self.ctrlX))
        #expect(model.handle(Self.ctrlK))
        #expect(model.agentsView.open?.confirmingStopAll == true)
        #expect(sent.all.isEmpty)
        // Moving waits while it asks, and never reaches the conversation behind.
        #expect(model.handle(.down))
        #expect(model.selectedAgentRow?.id == "call:t2")
        #expect(model.turnCursorId == nil)
        #expect(model.handle(.return))
        #expect(sent.commands == [.stopTask(id: "bk2wftbu9"), .stopTask(id: "a8319d")])
        #expect(sent.interrupts == 1)
        #expect(model.agentsView.open?.confirmingStopAll == false)
    }

    @Test func escapeWhileItAsksKeepsEverythingRunningAndTheViewOpen() {
        let model = opened()
        #expect(model.handle(Self.ctrlX))
        #expect(model.handle(Self.ctrlK))
        #expect(!model.handle(.character("x")))
        #expect(model.handle(.escape))
        #expect(model.agentsView.open?.confirmingStopAll == false)
        #expect(model.agentsView.open != nil)
        #expect(sent.all.isEmpty)
        model.confirmStopAll()
        #expect(sent.all.isEmpty)
    }

    @Test func controlKAloneOrTooLateDoesNothing() {
        let clock = TestClock()
        let model = opened(clock: clock)
        #expect(!model.handle(Self.ctrlK))
        #expect(model.handle(Self.ctrlX))
        clock.advance(AgentsViewState.chordWindow + 0.1)
        #expect(!model.handle(Self.ctrlK))
        #expect(model.agentsView.open?.confirmingStopAll == false)
    }

    @Test func withNothingToStopTheChordAsksNothing() {
        let model = opened(sessions: [F.session(status: .idle)])
        model.apply(.timeline(sessionId: F.claudeId, items: [], reset: true))
        #expect(model.handle(Self.ctrlX))
        #expect(model.handle(Self.ctrlK))
        #expect(model.agentsView.open?.confirmingStopAll == false)
    }

    @Test func controlLettersArriveAsTheirLetters() {
        #expect(KeyInput(key: "\u{0B}", modifiers: .control).canonical == Self.ctrlK)
        #expect(KeyInput(key: "\u{18}", modifiers: .control).canonical == Self.ctrlX)
        // Tab and Return keep their keys; without ⌃ nothing changes.
        #expect(KeyInput(key: "\t", modifiers: .control).canonical.key == "\t")
        #expect(KeyInput(key: "\r", modifiers: .control).canonical.key == "\r")
        #expect(KeyInput(key: "\u{0B}", modifiers: []).canonical.key == "\u{0B}")
    }

    // MARK: Table

    @Test func theKeysAreInTheShortcutTableAndCollideWithNothing() {
        #expect(ShortcutCatalog.collisions.isEmpty)
        #expect(ShortcutCatalog.hint(for: .openAgents) == "⇧⌘A")
        #expect(ShortcutCatalog.hint(for: .stopAllAgents) == "⌃X ⌃K")
        #expect(ShortcutCatalog.hint(for: .stopAgent) == "X")
        let active = ShortcutCatalog.active(for: .transient(.agents), session: F.session()).map(\.id)
        #expect(active.contains("agents-stop") && active.contains("agents-stop-all") && active.contains("agents-next"))
        let overlay = ShortcutCatalog.active(for: .transient(.shortcuts), session: F.session()).map(\.id)
        #expect(!overlay.contains("agents-next"))
        #expect(ShortcutCatalog.active(for: .composer(sessionId: F.claudeId), session: F.session()).map(\.id).contains("agents"))
    }

    @Test func theStripCountsWhatRunsAndOpensTheView() {
        let model = F.model(sent: sent)
        #expect(model.runningAgents(in: F.claudeId) == 2)
        #expect(AgentsStrip.text(2) == "2 agents running · ⇧⌘A")
        #expect(AgentsStrip.text(1) == "1 agent running · ⇧⌘A")
        #expect(model.runningAgents(in: "s-none") == 0)
    }
}
