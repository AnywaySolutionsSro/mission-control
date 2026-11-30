import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A7 review: ⌘K, then Escape (or an ask, then Escape) gives the keyboard back to where it was,
/// wherever ⌘K now opens; ⌘K, Return starts the next step; inside a session only ⌥↩ asks.
@MainActor
struct PaletteFocusReturnTests {
    typealias P = SupervisorPageFixtures
    typealias A = AssistantFixtures

    static let commandK = KeyInput(key: "k", modifiers: .command)

    /// ⌘K, then Escape as the palette's field reports it.
    func openAndEscape(_ model: AppModel) {
        #expect(model.handle(Self.commandK))
        #expect(model.palette != nil)
        PaletteActions(model: model).close()
        #expect(model.palette == nil)
    }

    @Test func commandFourThenPaletteThenEscapeKeepsTheComposer() {
        let (model, _) = P.page()
        #expect(model.handle(SupervisorPageTests.commandFour))
        #expect(model.supervisorPanel.isFocused)
        #expect(model.handle(Self.commandK))
        // The palette's field has the keyboard now, not the composer under it.
        #expect(!model.supervisorPanel.isFocused && model.palette?.returnTo == .supervisorComposer)
        PaletteActions(model: model).close()
        #expect(model.supervisorPanel.isFocused)
        // An ask from that composer: Escape then only leaves it.
        model.handle(Self.commandK)
        model.setPaletteQuery("and then?")
        model.askSupervisorFromPalette()
        #expect(model.supervisorPanel.isFocused && model.supervisorPanel.askedFrom == nil)
        // In the ⌘J panel over another area too.
        let (other, _) = P.page()
        other.show(.inbox)
        other.toggleSupervisorPanel()
        openAndEscape(other)
        #expect(other.supervisorPanel.isFocused && other.supervisorPanel.isOpen)
    }

    @Test func theBoardTheMemoryAndTheFeedGetTheKeyboardBackOnTheirRow() {
        let (model, _) = P.page()
        model.cancelSupervisorComposer(isDocked: true)
        let step = A.plan.steps[3].id
        model.takeBoard(row: step)
        openAndEscape(model)
        #expect(model.board.hasKeyboard && model.board.selection == step)

        model.chooseSupervisorTab(.memory)
        model.leaveBoard()
        model.takeMemory(row: P.notes[1].id)
        #expect(model.handle(Self.commandK))
        #expect(!model.supervisorPage.memory.hasKeyboard)
        PaletteActions(model: model).close()
        #expect(model.supervisorPage.memory.hasKeyboard && model.supervisorPage.memory.selection == P.notes[1].id)

        model.leaveMemory()
        model.suggestions.select(P.briefing.id)
        model.suggestions.takeKeyboard()
        openAndEscape(model)
        #expect(model.suggestions.hasKeyboard && model.suggestions.selection == P.briefing.id)
        // An ask from the feed, then Escape in the composer: back to the feed.
        model.handle(Self.commandK)
        model.setPaletteQuery("what is this briefing?")
        model.askSupervisorFromPalette()
        #expect(!model.suggestions.hasKeyboard || model.supervisorPanel.isFocused)
        model.suggestions.keyboardChanged(false)
        model.cancelSupervisorComposer(isDocked: true)
        #expect(model.suggestions.hasKeyboard && model.suggestions.selection == P.briefing.id)
    }

    @Test func aProjectPagesComposerAndFeedGetTheKeyboardBack() {
        let state = ProjectSupervisorState(
            projectPath: ProjectFixtures.path, summary: nil, ideas: [], thread: [], busy: false, suggestions: [SuggestionFixtures.env])
        let model = Models.projectPage(state: state)
        model.setEditing(.threadMessage, true)
        let token = model.projectPage?.composerFocusToken ?? 0
        openAndEscape(model)
        #expect(model.projectPage?.composerFocusToken == token + 1)
        model.setEditing(.threadMessage, false)
        let feed = model.projectFeed
        feed?.select(SuggestionFixtures.env.id)
        feed?.takeKeyboard()
        openAndEscape(model)
        #expect(feed?.hasKeyboard == true && feed?.selection == SuggestionFixtures.env.id)
        // A feed that went meanwhile gets nothing back.
        model.returnFocus(.feed(row: nil, project: true))
        model.closeProjectPage()
        model.returnFocus(.feed(row: "gone", project: true))
        #expect(model.projectFeed == nil)
        // The composer of a thread no one wants any more is not focused.
        model.returnFocus(.supervisorComposer)
        #expect(!model.supervisorPanel.isFocused)
    }

    @Test func startTheNextStepTakesTwoChordsOnThePageAndOnAProjectPage() {
        let (model, sent) = P.page()
        // The page leads with the first followed goal's next step.
        var chords = 0
        #expect(model.handle(Self.commandK))
        chords += 1
        #expect(model.palette?.rows.first?.title == "Start the next step: Lazy-load the catalogs")
        #expect(model.palette?.showsHighlight == true)
        model.choosePaletteRow()
        chords += 1
        #expect(chords == 2)
        let expected = "Write the brief for step 2 of the goal “Cut cold start under a second”"
        #expect(P.requests(sent).last == .sendSupervisorMessage(text: expected, context: model.supervisorContext(for: .supervisor)))
        // Typing replaces it with what matches.
        model.handle(Self.commandK)
        model.setPaletteQuery("memo")
        #expect(model.palette?.rows.map(\.title) == ["Memory"])
        model.closePalette()
        // No followed goal: no lead, and Return right after ⌘K does nothing.
        model.apply(.boardState([A.plan]))
        model.handle(Self.commandK)
        #expect(model.palette?.lead == nil && model.palette?.showsHighlight == false)
        model.closePalette()
        // A project page: that project's goals (followed first, else any).
        let (page, pageSent) = A.page([])
        page.handle(Self.commandK)
        #expect(page.palette?.rows.first?.title == "Start the next step: SessionBrain")
        page.choosePaletteRow()
        #expect(A.sentWithoutBoard(pageSent).last == .sendThreadMessage(projectPath: A.path, text: "Write the brief for step 4", ideaId: nil))
        // A folded goal is unfolded to open its step; a step no longer shown does nothing.
        page.toggleCollapsed(A.goalId)
        page.startStep(A.plan.steps[3].id)
        #expect(!page.board.collapsed.contains(A.goalId) && page.board.selection == A.plan.steps[3].id)
        let count = pageSent.all.count
        page.startStep(UUID())
        #expect(pageSent.all.count == count)
        #expect(page.perform(.startStep(A.plan.steps[3].id), sessionId: "s"))
    }

    @Test func insideASessionOnlyOptionReturnAsks() {
        let session = CommandModelTests().makeModel()
        session.apply(.supervisorBudget(ProjectFixtures.budget(.active)))
        let sent = SentMessages()
        session.onSend = { sent.record($0) }
        session.togglePalette()
        session.setPaletteQuery("why is login slow")
        #expect(session.palette?.rows.first?.action == .askSupervisor("why is login slow"))
        #expect(session.palette?.showsHighlight == false)
        session.choosePaletteRow()
        #expect(sent.all.isEmpty && session.palette != nil)
        session.movePaletteSelection(by: 1)
        session.choosePaletteRow()
        #expect(sent.all.isEmpty && session.palette != nil)
        // A click on the row still asks.
        session.choosePaletteRow(at: 0)
        #expect(sent.all.filter { if case .sendSupervisorMessage = $0 { true } else { false } }.count == 1)
    }

    @Test func anAskThatWaitsIsAddedToTheDraft() {
        let (model, _) = P.page()
        model.apply(.reconnecting(attempt: 1))
        model.supervisorPanel.draft = "Earlier thought"
        model.askSupervisor("New question", context: model.supervisorContext(for: .supervisor), returnTo: .none)
        #expect(model.supervisorPanel.draft == "Earlier thought\nNew question")
    }

    @Test func theMemoryTabIsWhatTheThreadIsTold() {
        let (model, _) = P.page()
        model.chooseSupervisorTab(.memory)
        #expect(model.supervisorTarget == .memory)
        #expect(model.panelContextLabel == "Memory · 5 notes")
        let context = model.supervisorContext(for: .memory)
        #expect(context.area == .supervisor && context.item == "Memory · 5 notes")
        #expect(context.excerpt.contains("- Decision (Global): We chose in-stream MCP"))
        #expect(AppModel.noteCount(1) == "1 note")
        #expect(model.activeShortcuts.contains { $0.id == "palette-ask" })
    }
}
