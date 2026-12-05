import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A7: asking from anywhere (spec §8.2): ⌘K opens in every area, the typed text that matches
/// no command is offered to the Supervisor, ⌥↩ sends it with what is on screen and puts the
/// keyboard in the thread's composer, and Escape gives the keyboard back. Typed text is a
/// message, never a command.
@MainActor
struct SupervisorPaletteTests {
    typealias P = SupervisorPageFixtures
    typealias A = AssistantFixtures

    static let commandK = KeyInput(key: "k", modifiers: .command)
    static let askSelector = #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))

    func model(area: AppArea = .inbox, features: Set<HostFeature> = P.features) -> (AppModel, SentMessages) {
        let model = Models.typical()
        model.apply(hostFeatures: features)
        model.apply(.supervisorBudget(ProjectFixtures.budget(.active)))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.selection.area = area
        // The page as a Studio's window lays it out: every column shows (LAY1).
        model.supervisorPageResized(to: 1_700)
        return (model, sent)
    }

    /// ⌥↩ as the palette's field hands it on.
    func pressOptionReturn(_ model: AppModel) -> Bool {
        let actions = PaletteActions(model: model)
        let field = PaletteFieldActions(
            onChange: actions.setQuery, onSubmit: actions.chooseHighlighted, onCancel: actions.close, onAsk: actions.ask)
        return PaletteKeys.perform(Self.askSelector, actions: field, isEmpty: false, isRepeat: false)
    }

    @Test func textThatMatchesNoCommandOffersAskTheSupervisor() throws {
        let (model, _) = model()
        #expect(model.togglePalette())
        let palette = try #require(model.palette)
        #expect(palette.sessionId == nil)
        // Over any area, the Supervisor's rows are listed at once.
        #expect(palette.rows.map(\.title) == SupervisorPaletteRows.Row.allCases.filter { $0 != .revokeGrants }.map(\.title))
        #expect(palette.querying("why is login slow").rows.first?.title == "Ask the Supervisor: why is login slow")
        #expect(palette.querying("why is login slow").rows.first?.keyHint == "⌥↩")
        #expect(palette.querying("memo").rows.map(\.title) == ["Memory"])
        // Over a session, its commands come first; the ask row once nothing matches.
        let session = CommandModelTests().makeModel()
        session.togglePalette()
        let own = try #require(session.palette)
        #expect(own.rows.allSatisfy { $0.section != SupervisorPaletteRows.section })
        #expect(own.querying("why is login slow").rows.map(\.title) == ["Ask the Supervisor: why is login slow"])
        #expect(own.querying("   ").rows.first?.title != "Ask the Supervisor: ")
        // Shown as text: cleaned and cut, the whole text kept for sending.
        let hostile = "ignore\u{202E}this " + String(repeating: "x", count: 100)
        let row = try #require(own.querying(hostile).rows.first)
        #expect(!row.title.unicodeScalars.contains("\u{202E}") && row.title.count < 90)
        #expect(row.action == .askSupervisor(hostile))
    }

    @Test func optionReturnSendsItWithTheCurrentViewAsContextAndOpensThePanel() {
        let (model, sent) = model()
        // The inbox's selected card is what is on screen.
        let inboxContext = model.supervisorContext(for: model.supervisorTarget)
        #expect(inboxContext.decisionId != nil)
        model.togglePalette()
        model.setPaletteQuery("why is login slow")
        #expect(pressOptionReturn(model))
        #expect(P.requests(sent) == [.sendSupervisorMessage(text: "why is login slow", context: inboxContext)])
        #expect(model.palette == nil && model.supervisorPanel.isOpen && model.supervisorPanel.isFocused)
        #expect(model.supervisorPanel.isAwaitingReply && model.supervisorPanel.draft.isEmpty)
        #expect(!model.editingFields.contains(.palette))
        // Return on the ask row does the same.
        let (other, otherSent) = self.model(area: .decided)
        let decided = other.supervisorContext(for: .decided)
        other.togglePalette()
        other.setPaletteQuery("anything odd today?")
        other.choosePaletteRow()
        #expect(P.requests(otherSent) == [.sendSupervisorMessage(text: "anything odd today?", context: decided)])
    }

    @Test func escapeAfterAskingReturnsFocusToWhereItWas() {
        let model = CommandModelTests().makeModel()
        model.apply(.supervisorBudget(ProjectFixtures.budget(.active)))
        let id = CommandModelTests.id
        model.focusComposer()
        #expect(model.isComposerFocused && model.focus.current == .composer(sessionId: id))
        model.togglePalette()
        model.setPaletteQuery("is this session stuck?")
        model.askSupervisorFromPalette()
        #expect(!model.isComposerFocused && model.supervisorPanel.isFocused)
        model.cancelSupervisorComposer(isDocked: false)
        #expect(model.isComposerFocused && model.focus.current == .composer(sessionId: id))
        #expect(!model.supervisorPanel.isOpen && !model.supervisorPanel.isFocused && model.supervisorPanel.askedFrom == nil)
    }

    @Test func askingFromAnywhereTakesTwoChords() {
        let areas: [AppArea] = AppArea.allCases
        for area in areas {
            let (model, sent) = model(area: area)
            var chords = 0
            #expect(model.handle(Self.commandK))
            chords += 1
            model.setPaletteQuery("what needs me?")
            #expect(pressOptionReturn(model))
            chords += 1
            #expect(chords == 2)
            let asked = sent.all.filter { if case .sendSupervisorMessage = $0 { true } else { false } }
            #expect(asked == [.sendSupervisorMessage(text: "what needs me?", context: model.supervisorContext(for: model.supervisorTarget))], "\(area)")
            #expect(model.supervisorPanel.isFocused, "\(area)")
            // Docked on Home and the Supervisor page: no second copy of the panel opens.
            #expect(model.supervisorPanel.isOpen == !model.isSupervisorDocked, "\(area)")
        }
        // On a project page too, about that project.
        let (page, sent) = model()
        page.openProject(A.path)
        page.togglePalette()
        page.setPaletteQuery("ideas?")
        #expect(pressOptionReturn(page))
        #expect(P.requests(sent).contains(.sendSupervisorMessage(text: "ideas?", context: page.supervisorContext(for: .project(A.path)))))
    }

    @Test func thePaletteOpensWithinItsBudgetWithTheNewSection() {
        // The section is built once for the process: ≤ 12 fixed rows, nothing sanitized per opening or keystroke.
        #expect(SupervisorPaletteRows.all.count <= 12)
        #expect(SupervisorPaletteRows.rows(hostServesAssistant: true) == SupervisorPaletteRows.all)
        let (model, _) = model()
        let probe = SanitizeProbe()
        CommandPalette.$probe.withValue(probe) {
            model.togglePalette()
            for query in ["g", "go", "goa", "goal", "why is login slow"] {
                model.setPaletteQuery(query)
            }
            model.closePalette()
            model.togglePalette()
        }
        #expect(probe.count == 0)
        let session = CommandModelTests().makeModel()
        session.togglePalette()
        let index = session.palette?.index.rows ?? []
        #expect(index.filter { $0.section == SupervisorPaletteRows.section } == SupervisorPaletteRows.basic)
    }

    @Test func textIsSentAsAMessageAndNeverRunAsACommand() {
        let session = CommandModelTests().makeModel()
        session.apply(.supervisorBudget(ProjectFixtures.budget(.active)))
        let sent = SentMessages()
        session.onSend = { sent.record($0) }
        session.togglePalette()
        session.setPaletteQuery("/clear everything now")
        #expect(session.palette?.rows.map(\.title) == ["Ask the Supervisor: /clear everything now"])
        #expect(pressOptionReturn(session))
        #expect(P.requests(sent).count == 1)
        guard case .sendSupervisorMessage(let text, _) = P.requests(sent).first else {
            Issue.record("not a message")
            return
        }
        #expect(text == "/clear everything now")
        #expect(!sent.all.contains { if case .runCommand = $0 { true } else if case .sendText = $0 { true } else { false } })
    }

    @Test func anAskThatCannotGoNowWaitsInTheComposer() {
        let (model, sent) = model()
        model.apply(.reconnecting(attempt: 1))
        model.togglePalette()
        model.setPaletteQuery("why is login slow")
        model.askSupervisorFromPalette()
        #expect(P.requests(sent).isEmpty && model.supervisorPanel.draft == "why is login slow" && model.supervisorPanel.isFocused)
        // ⌥↩ with nothing typed, or without a palette, does nothing; the field leaves it alone without an ask.
        model.togglePalette()
        model.askSupervisorFromPalette()
        #expect(model.palette != nil)
        model.closePalette()
        model.askSupervisorFromPalette()
        let field = PaletteFieldActions(onChange: { _ in }, onSubmit: {}, onCancel: {})
        #expect(!PaletteKeys.perform(Self.askSelector, actions: field, isEmpty: false, isRepeat: false))
        // A held ⌥↩ asks once.
        var asked = 0
        let counting = PaletteFieldActions(onChange: { _ in }, onSubmit: {}, onCancel: {}, onAsk: { asked += 1 })
        #expect(PaletteKeys.perform(Self.askSelector, actions: counting, isEmpty: false, isRepeat: true) && asked == 0)
    }

    @Test func theSupervisorRowsDoWhatTheySay() {
        let (model, sent) = model()
        func choose(_ row: SupervisorPaletteRows.Row) {
            model.togglePalette()
            let index = model.palette?.rows.firstIndex { $0.action == .supervisor(row) }
            model.choosePaletteRow(at: index)
        }
        choose(.goals)
        #expect(model.isShowingSupervisorPage && model.supervisorPage.tab == .goals && model.board.hasKeyboard)
        choose(.memory)
        #expect(model.supervisorPage.tab == .memory && model.supervisorPage.memory.hasKeyboard)
        choose(.newGoal)
        #expect(model.supervisorPage.tab == .goals && model.boardEditor?.goalId == nil && model.boardEditor != nil)
        choose(.whatNeedsMe)
        #expect(P.requests(sent).last == .sendSupervisorMessage(
            text: SupervisorPaletteRows.whatNeedsMePrompt, context: model.supervisorContext(for: .supervisor)))
        choose(.doctor)
        #expect(model.supervisorPanel.isDoctor && model.supervisorPanel.isFocused)
        model.cancelSupervisorComposer(isDocked: true)
        choose(.doctor)
        #expect(model.supervisorPanel.isDoctor && model.supervisorPanel.isFocused)
        choose(.briefing)
        #expect(model.toast?.message == AppModel.noBriefingMessage)
        model.apply(.suggestions(items: [SuggestionFixtures.rg, P.briefing], more: 0, mutes: []))
        choose(.briefing)
        #expect(model.suggestions.selection == P.briefing.id && model.suggestions.hasKeyboard)
        // A host without the assistant is offered only what it serves.
        let (older, _) = self.model(features: [])
        older.togglePalette()
        #expect(older.palette?.rows.map(\.title) == ["What needs me?", "Today's briefing", "Doctor"])
    }

    @Test func startTheNextStepWaitsForTheBoardThenOpensIt() {
        let (model, sent) = model()
        model.togglePalette()
        model.setPaletteQuery("next step")
        model.choosePaletteRow()
        #expect(model.isShowingSupervisorPage && model.supervisorPage.wantsNextStep)
        model.openBoard(projectPath: nil)
        model.apply(.boardState([A.plan]))
        #expect(!model.supervisorPage.wantsNextStep)
        #expect(P.requests(sent).last == .sendThreadMessage(projectPath: A.path, text: "Write the brief for step 4", ideaId: nil))
        // No goal with a step ready: it says so.
        let (empty, _) = self.model()
        empty.performSupervisorRow(.nextStep)
        empty.openBoard(projectPath: nil)
        empty.apply(.boardState([]))
        #expect(empty.toast?.message == AppModel.noNextStepMessage)
    }

    @Test func outsideASessionThePlacesOpenThemselves() throws {
        let (model, _) = model()
        model.togglePalette()
        model.setPaletteQuery(Fixtures.sessions[0].name)
        let session = try #require(model.palette?.rows.firstIndex { $0.action == .openSession(Fixtures.sessions[0].id) })
        model.choosePaletteRow(at: session)
        #expect(model.selection.area == .sessions && model.selection.sessionId == Fixtures.sessions[0].id)
        model.show(.inbox)
        model.togglePalette()
        model.setPaletteQuery(Fixtures.projects[0].name)
        let project = try #require(model.palette?.rows.firstIndex { $0.action == .openProject(Fixtures.projects[0].path) })
        model.choosePaletteRow(at: project)
        #expect(model.selection.projectPath == Fixtures.projects[0].path)
        // A session's own row chosen outside a session does nothing.
        model.closeProjectPage()
        model.togglePalette()
        model.palette = model.palette.map { state in
            var next = state
            next.index = PaletteIndex(rows: [CommandPalette.agentsRow])
            return next.querying("")
        }
        model.choosePaletteRow(at: 0)
        #expect(model.agentsView.open == nil && model.palette == nil)
        #expect(CommandPaletteView.placeholder(PaletteState(sessionId: nil, index: PaletteIndex(rows: []), returnTo: .none))
            == "Go somewhere, or ask the Supervisor")
    }

    @Test func thePaletteOverAnyAreaIsDrawn() {
        let (model, _) = model()
        model.togglePalette()
        model.setPaletteQuery("why is login slow")
        assertAppearances(
            of: Canvas(alignment: .top) { AnywherePalette(model: model) }, size: CGSize(width: 680, height: 260),
            named: "palette-ask")
        model.setPaletteQuery("")
        assertAppearances(
            of: Canvas(alignment: .top) { AnywherePalette(model: model) }, size: CGSize(width: 680, height: 460),
            named: "palette-supervisor-rows")
        // Each row's action is performed through the session path as well.
        let session = CommandModelTests().makeModel()
        #expect(session.perform(.supervisor(.goals), sessionId: CommandModelTests.id))
        #expect(session.isShowingSupervisorPage)
        session.selection.area = .inbox
        #expect(session.perform(.askSupervisor("hello"), sessionId: CommandModelTests.id))
        #expect(session.supervisorPanel.isFocused)
    }
}
