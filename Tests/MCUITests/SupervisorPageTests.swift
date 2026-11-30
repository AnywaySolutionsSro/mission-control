import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A7: the Supervisor page (spec §8.1): ⌘4 shows it with the keyboard in its composer; it
/// holds the board, the global thread docked and G7's feed; nothing on it moves the keyboard.
@MainActor
struct SupervisorPageTests {
    typealias P = SupervisorPageFixtures
    typealias A = AssistantFixtures

    static let commandFour = KeyInput(key: "4", modifiers: .command)
    /// A Studio's window less the rail, and a 13-inch laptop's.
    static let studio = CGSize(width: 1_520, height: 900)
    static let laptop = CGSize(width: 1_080, height: 780)

    @Test func commandFourOpensThePageAndFocusesItsComposer() {
        let model = Models.typical()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.selection.area = .inbox
        #expect(model.handle(Self.commandFour))
        #expect(model.selection.area == .supervisor && model.isShowingSupervisorPage)
        #expect(model.supervisorPanel.isFocused && model.isTextInputFocused)
        // The thread is the page's own column: docked, subscribed once, no ⌘J panel over it.
        #expect(model.isSupervisorDocked && !model.supervisorPanel.isOpen)
        #expect(sent.all == [.openSupervisor])
        #expect(ShortcutCatalog.hint(for: .showArea(.supervisor)) == "⌘4")
        #expect(ShortcutCatalog.hint(for: .showArea(.dashboard)) == "⌘5")
        #expect(KeyMap.intent(for: Self.commandFour) == .showArea(.supervisor))
        // ⌘J on the page moves the keyboard out of the composer and back, as on Home.
        model.toggleSupervisorPanel()
        #expect(!model.supervisorPanel.isFocused && !model.supervisorPanel.isOpen)
        model.toggleSupervisorPanel()
        #expect(model.supervisorPanel.isFocused)
        // Escape there leaves the composer; the page stays.
        model.cancelSupervisorComposer(isDocked: true)
        #expect(!model.supervisorPanel.isFocused && model.selection.area == .supervisor)
        // Leaving the page closes the thread no other view wants.
        model.show(.inbox)
        #expect(sent.all.last == .closeSupervisor)
    }

    @Test func thePageShowsBoardThreadAndFeed() {
        let (model, _) = P.page()
        model.cancelSupervisorComposer(isDocked: true)
        for (size, name) in [(Self.studio, "supervisor-page-studio"), (Self.laptop, "supervisor-page-laptop")] {
            assertAppearances(of: SupervisorPage(model: model).background(Palette.canvas), size: size, named: name)
        }
        // A Studio's window has every column; a laptop's hides the goals and keeps the feed.
        #expect(SupervisorPageLayout.hasGoalsColumn(width: Self.studio.width))
        #expect(!SupervisorPageLayout.hasGoalsColumn(width: Self.laptop.width))
        #expect(SupervisorPageLayout.hasFeedColumn(width: Self.laptop.width))
        #expect(SupervisorPageHeader.subtitle(model) == "2 open goals · all projects")
    }

    @Test func theMemoryTabAndAnOlderHostAreDrawnToo() {
        let (model, _) = P.page()
        model.chooseSupervisorTab(.memory)
        model.takeMemory(row: P.notes[2].id)
        // A Studio's width: the memory has its column (a laptop's hides it, LAY1).
        assertAppearances(of: SupervisorPage(model: model).background(Palette.canvas), size: Self.studio, named: "supervisor-page-memory")
        // A host without the assistant: the thread and the feed, and a line on why no goals.
        let older = Models.typical()
        older.show(.supervisor)
        #expect(SupervisorPageHeader.subtitle(older) == "Goals and memory need a newer Octopod on the Studio.")
        assertAppearances(
            of: SupervisorPage(model: older).background(Palette.canvas), size: Self.studio, named: "supervisor-page-older-host")
    }

    @Test func theTabsSwitchWhatTheFirstColumnShows() {
        let (model, _) = P.page()
        let tabs = SupervisorPageTabs(model: model)
        tabs.choose(.memory)
        #expect(model.supervisorPage.tab == .memory)
        tabs.choose(.goals)
        #expect(model.supervisorPage.tab == .goals)
        #expect(SupervisorPageTab.allCases.map(\.title) == ["Goals", "Memory"])
        #expect(Set(SupervisorPageTab.allCases.map(SupervisorPageTabs.symbol)).count == 2)
        #expect(AppArea.supervisor.title == "Supervisor" && AppArea.supervisor.id == 4 && AppArea.dashboard.id == 5)
        #expect(Sidebar.count(for: .supervisor, model: model) == 0)
    }

    @Test func nothingOnThePageMovesFocusWhenAFeedItemArrives() {
        let (model, sent) = P.page()
        model.supervisorPanel.draft = "half a thought"
        let before = P.requests(sent)
        model.apply(.suggestions(items: [SuggestionFixtures.macOS, P.briefing], more: 3, mutes: []))
        model.apply(.goalUpdated(GoalWithSteps(goal: A.goal("Tidy the docs", id: Fixtures.id(904)), steps: [])))
        model.apply(.memoryNotes(notes: [P.note(9, "Arrived just now")], more: 0))
        model.apply(.globalNotes([P.note(9, "Arrived just now")]))
        let message = A.message(20, .savePlan(SupervisorCardTests.longPlan(steps: 2)), project: ThreadMessage.globalThread)
        model.apply(.threadMessage(message))
        model.apply(.proposalUpdated(A.record(message)))
        #expect(model.supervisorPanel.isFocused && model.supervisorPanel.draft == "half a thought")
        #expect(!model.board.hasKeyboard && !model.supervisorPage.memory.hasKeyboard && !model.suggestions.hasKeyboard)
        #expect(model.assistantCards.focused == nil && model.selection.area == .supervisor && model.palette == nil)
        #expect(P.requests(sent) == before)
    }

    @Test func thePageSendsItsBoardAsContext() {
        let (model, sent) = P.page()
        #expect(model.supervisorTarget == .supervisor)
        #expect(model.panelContextLabel == "Supervisor · 2 open goals")
        let context = model.supervisorContext(for: .supervisor)
        #expect(context.area == .supervisor && context.item == "2 open goals")
        #expect(context.excerpt.contains("- Ship the Supervisor brain (mission-control) · 2 / 5 · next: SessionBrain"))
        #expect(context.excerpt.contains("- Cut cold start under a second · 0 / 2 · next: Lazy-load the catalogs"))
        model.supervisorPanel.draft = "What next?"
        model.sendSupervisorMessage()
        #expect(P.requests(sent) == [.sendSupervisorMessage(text: "What next?", context: context)])
        #expect(AppModel.goalCount(1) == "1 open goal")
        #expect(model.quickActions(for: .supervisor).isEmpty)
    }

    @Test func returnOnAStepOfTheGlobalBoardOpensItWhereItCanBeWritten() {
        let (model, sent) = P.page()
        // A project's step: the project's page opens and its thread is asked for the brief.
        model.takeBoard(row: A.plan.steps[3].id)
        #expect(model.boardKey(.return))
        #expect(model.selection.projectPath == A.path)
        #expect(P.requests(sent).last == .sendThreadMessage(projectPath: A.path, text: "Write the brief for step 4", ideaId: nil))
        // A step of a goal of no project: the global thread is asked.
        model.closeProjectPage()
        model.show(.supervisor)
        model.openBoard(projectPath: nil)
        model.apply(.boardState([A.plan, P.coldStart]))
        model.takeBoard(row: P.coldStart.steps[1].id)
        #expect(model.boardKey(.return))
        let expected = "Write the brief for step 2 of the goal “Cut cold start under a second”"
        #expect(P.requests(sent).last == .sendSupervisorMessage(text: expected, context: model.supervisorContext(for: .supervisor)))
        #expect(model.supervisorPanel.isFocused)
        // A step with a live session shows that session.
        let live = A.step(6, goal: P.coldStart.id, session: Fixtures.sessions[0].id, derived: .running)
        model.apply(.goalUpdated(GoalWithSteps(goal: P.coldStart.goal, steps: [live])))
        model.takeBoard(row: live.id)
        #expect(model.boardKey(.return))
        #expect(model.selection.area == .sessions && model.selection.sessionId == Fixtures.sessions[0].id)
    }

    @Test func returnOnAStepWithAnOpenBriefFocusesItsCardOnTheProjectPage() {
        let brief = A.message(21, .startBrief(A.brief("SessionBrain", step: A.plan.steps[3].id)))
        let (model, _) = P.page()
        model.apply(.proposalUpdated(A.record(brief)))
        model.takeBoard(row: A.plan.steps[3].id)
        #expect(model.boardKey(.return))
        #expect(model.selection.projectPath == A.path && model.assistantCards.focused == A.record(brief).id)
    }
}

/// A7: the window draws the page and the palette over any area, and the overlay lists the
/// memory view's keys while it shows.
@MainActor
struct SupervisorPageWindowTests {
    typealias P = SupervisorPageFixtures

    @Test func theWindowDrawsThePageAndThePaletteOverAnyArea() throws {
        let (model, _) = P.page()
        model.togglePalette()
        let root = RootView(model: model, terminalHost: nil)
        let png = withoutAnimations { renderPNG(NSHostingController(rootView: root), size: SnapshotSize.window) }
        #expect(png != nil && model.palette?.sessionId == nil)
        // The composer's Escape goes through the same model call, docked or not.
        let composer = SupervisorPanelComposer(model: model, panel: model.supervisorPanel, isDocked: true)
        model.closePalette()
        model.supervisorPanel.isFocused = true
        #expect(!composer.command(.cancel))
        #expect(!model.supervisorPanel.isFocused)
    }

    @Test func theOverlayListsTheMemoryKeysWhileItShows() {
        let (model, _) = P.page()
        // A Studio's page, where the column shows (LAY1: its keys are listed only then).
        model.supervisorPageResized(to: SupervisorPageTests.studio.width)
        model.chooseSupervisorTab(.memory)
        #expect(model.activeShortcuts.contains { $0.scope == .memory } && !model.activeShortcuts.contains { $0.scope == .board })
        model.chooseSupervisorTab(.goals)
        #expect(model.activeShortcuts.contains { $0.scope == .board } && !model.activeShortcuts.contains { $0.scope == .memory })
        #expect(ShortcutGroup.title(for: .palette) == "Command palette")
        #expect(ShortcutGroup.title(for: .memory) == "Memory")
        #expect(ShortcutGroup.title(for: .noteEditor) == "Editing a note")
        #expect(AssistantKeys.hint(for: .askSupervisor, in: .palette) == "⌥↩")
    }
}
