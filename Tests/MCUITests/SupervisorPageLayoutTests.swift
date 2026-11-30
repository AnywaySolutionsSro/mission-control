import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// LAY1: the Supervisor page's columns. Goals or memory (narrow, can be hidden) | the thread
/// (the main column) | the feed, each as wide as ruled at every page width; the keyboard is
/// never lost when a column goes; no suggestion's title is ever cut.
@MainActor
struct SupervisorPageLayoutTests {
    typealias L = SupervisorPageLayout
    typealias P = SupervisorPageFixtures

    static let widths: [CGFloat] = [1_700, 1_300, 1_100, 900]

    // MARK: Columns

    @Test func eachWidthGetsTheRuledColumns() {
        let state = SupervisorColumnsState()
        let wide = L.columns(width: 1_700, state: state)
        #expect(wide.goals == .column && wide.feed == .column)
        #expect(wide.chatWidth == 1_700 - 2 * L.inset - L.goalsWidth - L.feedWidth - 2 * L.gap)
        let studio = L.columns(width: 1_300, state: state)
        #expect(studio.goals == .column && studio.feed == .column)
        let laptop = L.columns(width: 1_100, state: state)
        #expect(laptop.goals == .hidden && laptop.feed == .column)
        #expect(laptop.chatWidth == 1_100 - 2 * L.inset - L.feedWidth - L.gap)
        let narrow = L.columns(width: 900, state: state)
        #expect(narrow.goals == .hidden && narrow.feed == .hidden && narrow.chatWidth == 900 - 2 * L.inset)
        // The ruled sizes, and the thread never under its minimum at any width.
        #expect((280...320).contains(L.goalsWidth) && (420...480).contains(L.feedWidth))
        #expect(L.chatMinWidth == 520 && L.messageMaxWidth == 760)
        for width in Self.widths + [1_299, 999, 600] {
            #expect(L.columns(width: width, state: state).chatWidth >= L.chatMinWidth)
        }
        // Just under a threshold the column goes; at it, it shows.
        #expect(L.columns(width: 1_299, state: state).goals == .hidden && L.columns(width: 999, state: state).feed == .hidden)
    }

    @Test func whatTheUserAskedMovesOnlyTheColumnsItMay() {
        let hidden = SupervisorColumnsState(goalsCollapsed: true)
        #expect(L.columns(width: 1_700, state: hidden).goals == .hidden)
        #expect(L.columns(width: 1_700, state: hidden).chatWidth == 1_700 - 2 * L.inset - L.feedWidth - L.gap)
        // Shown over the thread on a narrow page: the thread keeps its width.
        let asked = SupervisorColumnsState(goalsOverlay: true, feedOverlay: true)
        let narrow = L.columns(width: 900, state: asked)
        #expect(narrow.goals == .overlay && narrow.feed == .overlay && narrow.chatWidth == 900 - 2 * L.inset)
        // A wide page ignores "over the thread": the feed is a column, the goals follow "hidden".
        let wide = L.columns(width: 1_700, state: asked)
        #expect(wide.goals == .column && wide.feed == .column)
        #expect(L.Placement.overlay.isShown && L.Placement.column.isShown && !L.Placement.hidden.isShown)
    }

    // MARK: Toggles

    @Test func theGoalsToggleHidesTheColumnOnAWidePageAndKeepsIt() {
        let (model, _) = P.page()
        var saved: [Bool] = []
        model.supervisorPage.useGoalsColumnPreference(collapsed: false) { saved.append($0) }
        model.supervisorPageResized(to: 1_700)
        #expect(model.supervisorPage.columns.goals == .column)
        #expect(model.toggleGoalsColumn())
        #expect(model.supervisorPage.columns.goals == .hidden && saved == [true])
        #expect(model.perform(.toggleGoalsColumn, isCommandChord: true))
        #expect(model.supervisorPage.columns.goals == .column && saved == [true, false])
        // The feed has its column here: its toggle does nothing.
        #expect(!model.toggleFeedColumn())
        // Off the page neither does anything.
        model.show(.inbox)
        #expect(!model.toggleGoalsColumn() && !model.perform(.toggleFeedColumn, isCommandChord: true))
        #expect(saved == [true, false])
    }

    @Test func aNarrowPageShowsColumnsOverTheThreadForThisVisit() {
        let (model, _) = P.page()
        var saved: [Bool] = []
        model.supervisorPage.useGoalsColumnPreference(collapsed: false) { saved.append($0) }
        model.supervisorPageResized(to: 900)
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPage.columns.feed == .hidden)
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        #expect(model.supervisorPage.columns.goals == .overlay && model.supervisorPage.columns.feed == .overlay)
        #expect(saved.isEmpty)
        // Widening past the feed's threshold makes it a column; past the goals', the same.
        model.supervisorPageResized(to: 1_100)
        #expect(model.supervisorPage.columns.feed == .column && model.supervisorPage.columns.goals == .overlay)
        model.supervisorPageResized(to: 1_700)
        #expect(model.supervisorPage.columns.goals == .column)
        // Back to narrow: nothing is over the thread until asked again.
        model.supervisorPageResized(to: 900)
        #expect(!model.supervisorPage.columnsState.goalsOverlay && !model.supervisorPage.columnsState.feedOverlay)
        #expect(model.toggleGoalsColumn())
        // The same width again changes nothing; choosing the page again puts the overlays away.
        model.supervisorPageResized(to: 900)
        #expect(model.supervisorPage.columns.goals == .overlay)
        model.show(.inbox)
        model.show(.supervisor)
        #expect(model.supervisorPage.columns.goals == .hidden)
    }

    @Test func theKeysAreInTheCatalogAndWorkFromTheComposer() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 900)
        #expect(model.supervisorPanel.isFocused)
        #expect(ShortcutCatalog.hint(for: .toggleGoalsColumn) == "⌃⌘G")
        #expect(ShortcutCatalog.hint(for: .toggleFeedColumn) == "⌃⌘U")
        #expect(ShortcutCatalog.collisions.isEmpty)
        #expect(model.handle(KeyInput(key: "g", modifiers: [.control, .command])))
        #expect(model.handle(KeyInput(key: "u", modifiers: [.control, .command])))
        #expect(model.supervisorPage.columns.goals == .overlay && model.supervisorPage.columns.feed == .overlay)
        // Typing went on: the composer kept the keyboard.
        #expect(model.supervisorPanel.isFocused)
    }

    // MARK: Focus

    @Test func aColumnThatGoesHandsItsKeyboardToTheComposer() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 1_700)
        model.cancelSupervisorComposer(isDocked: true)
        model.takeBoard(row: AssistantFixtures.plan.id)
        #expect(model.toggleGoalsColumn())
        #expect(!model.board.hasKeyboard && model.supervisorPanel.isFocused)
        // The memory tab's list, gone because the window narrowed.
        #expect(model.toggleGoalsColumn())
        model.chooseSupervisorTab(.memory)
        model.cancelSupervisorComposer(isDocked: true)
        model.takeMemory(row: P.notes[0].id)
        model.supervisorPageResized(to: 1_100)
        #expect(!model.supervisorPage.memory.hasKeyboard && model.supervisorPanel.isFocused)
        // The feed over a narrow page's thread, put away.
        model.supervisorPageResized(to: 900)
        #expect(model.toggleFeedColumn())
        model.cancelSupervisorComposer(isDocked: true)
        model.suggestions.select(model.suggestions.rows[0].id)
        model.suggestions.keyboardChanged(true)
        #expect(model.toggleFeedColumn())
        #expect(!model.suggestions.hasKeyboard && model.supervisorPanel.isFocused)
        // A column that goes without the keyboard leaves the keyboard where it is.
        model.cancelSupervisorComposer(isDocked: true)
        #expect(model.toggleGoalsColumn() && model.toggleGoalsColumn())
        #expect(!model.supervisorPanel.isFocused)
        // A goal's title being typed counts as the keyboard.
        model.chooseSupervisorTab(.goals)
        #expect(model.toggleGoalsColumn())
        model.beginNewGoal()
        #expect(model.goalsColumnHasKeyboard)
        #expect(model.toggleGoalsColumn())
        #expect(model.supervisorPanel.isFocused)
    }

    @Test func thePageWantsTheBoardWithTheGoalsColumnHidden() {
        let model = Models.typical()
        model.apply(hostFeatures: P.features)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.show(.supervisor)
        // A laptop's width: no goals column, yet the header counts the open goals.
        _ = renderPNG(NSHostingController(rootView: SupervisorPage(model: model)), size: CGSize(width: 1_100, height: 700))
        #expect(model.supervisorPage.columns.goals == .hidden)
        #expect(sent.all.contains(.openBoard) && model.board.projectPath == nil)
    }

    // MARK: Round 1

    @Test func paletteRowsShowTheirColumnBeforeGivingItTheKeyboard() {
        // A laptop's page: the goals column shows over the thread.
        let (model, _) = P.page()
        model.supervisorPageResized(to: 1_100)
        model.performSupervisorRow(.goals)
        #expect(model.supervisorPage.columns.goals == .overlay && model.board.hasKeyboard)
        model.resetSupervisorOverlays()
        model.performSupervisorRow(.memory)
        #expect(model.supervisorPage.columns.goals == .overlay && model.supervisorPage.memory.hasKeyboard)
        model.resetSupervisorOverlays()
        model.performSupervisorRow(.newGoal)
        #expect(model.supervisorPage.columns.goals == .overlay && model.boardEditor != nil)
        model.cancelGoalEditor()
        // A Studio's page with the column hidden: it comes back, and that is kept.
        let (wide, _) = P.page()
        var saved: [Bool] = []
        wide.supervisorPage.useGoalsColumnPreference(collapsed: true) { saved.append($0) }
        wide.supervisorPageResized(to: 1_700)
        #expect(wide.supervisorPage.columns.goals == .hidden)
        wide.performSupervisorRow(.goals)
        #expect(wide.supervisorPage.columns.goals == .column && wide.board.hasKeyboard && saved == [false])
        // Before the page was ever laid out, the column shows whatever the width turns out to be.
        let (fresh, _) = P.page()
        fresh.supervisorPage.useGoalsColumnPreference(collapsed: true) { _ in }
        fresh.performSupervisorRow(.memory)
        #expect(fresh.supervisorPage.columnsState.goalsOverlay && !fresh.supervisorPage.columnsState.goalsCollapsed)
        // Today's briefing on a narrow page: the feed shows over the thread with its row.
        let (narrow, _) = P.page()
        narrow.supervisorPageResized(to: 900)
        narrow.performSupervisorRow(.briefing)
        #expect(narrow.supervisorPage.columns.feed == .overlay && narrow.suggestions.hasKeyboard)
        // A wide page's feed is a column already.
        wide.performSupervisorRow(.briefing)
        #expect(wide.supervisorPage.columns.feed == .column && !wide.supervisorPage.columnsState.feedOverlay)
    }

    @Test func escapeClosesTheLastOverlayFirst() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 900)
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        // In the composer: the feed (shown last), then the goals; the composer keeps the keyboard.
        let composer = SupervisorPanelComposer(model: model, panel: model.supervisorPanel, isDocked: true)
        #expect(composer.command(.cancel))
        #expect(model.supervisorPage.columns.feed == .hidden && model.supervisorPage.columns.goals == .overlay)
        #expect(composer.command(.cancel))
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPanel.isFocused)
        // Then the composer's own Escape: it lets go.
        #expect(!composer.command(.cancel) && !model.supervisorPanel.isFocused)
        // Shown the other way round, the goals go first; from the window's Escape too.
        #expect(model.toggleFeedColumn() && model.toggleGoalsColumn())
        #expect(model.perform(.cancel))
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPage.columns.feed == .overlay)
        #expect(model.perform(.cancel) && model.supervisorPage.columns.feed == .hidden)
        #expect(!model.closeLastSupervisorOverlay())
        // Off the page nothing of this runs.
        model.show(.inbox)
        #expect(!model.closeLastSupervisorOverlay())
    }

    @Test func aClickOnTheThreadOrComposerClosesTheOverlays() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 900)
        let view = SupervisorPageColumns(model: model, columns: model.supervisorPage.columns, width: 900)
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        view.closeOverlays()
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPage.columns.feed == .hidden)
        // A click in the composer's text does it too; the floating ⌘J panel's composer never.
        #expect(model.toggleFeedColumn())
        SupervisorPanelComposer(model: model, panel: model.supervisorPanel, isDocked: false).clicked()
        #expect(model.supervisorPage.columns.feed == .overlay)
        SupervisorPanelComposer(model: model, panel: model.supervisorPanel, isDocked: true).clicked()
        #expect(model.supervisorPage.columns.feed == .hidden)
        // The composer taking the keyboard in code (a palette closing) closes nothing.
        #expect(model.toggleFeedColumn())
        model.supervisorPanel.isFocused = true
        #expect(model.supervisorPage.columns.feed == .overlay)
        model.resetSupervisorOverlays()
        // Nothing over the thread: nothing changes.
        view.closeOverlays()
        #expect(SupervisorPageColumns.overlayHeight(composerTop: nil) == nil)
        #expect(SupervisorPageColumns.overlayHeight(composerTop: 600) == 600 - Metrics.sm)
        #expect(SupervisorPageColumns.overlayHeight(composerTop: 2) == 0)
    }

    @Test func anEditorKeepsWhatWasTypedWhenItsColumnGoes() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 1_700)
        // Nothing typed: put away.
        model.beginNewGoal()
        #expect(model.toggleGoalsColumn())
        #expect(model.boardEditor == nil && model.supervisorPanel.isFocused)
        // Something typed: kept, and back with the column.
        #expect(model.toggleGoalsColumn())
        model.beginNewGoal()
        model.updateGoalEditor("Ship the layout")
        #expect(model.toggleGoalsColumn())
        #expect(model.boardEditor?.text == "Ship the layout")
        #expect(model.toggleGoalsColumn())
        model.cancelGoalEditor()
        // A note left as it was: put away; changed: kept.
        model.chooseSupervisorTab(.memory)
        let note = model.shownMemoryNotes[0]
        model.beginEditNote(note)
        #expect(model.toggleGoalsColumn())
        #expect(model.supervisorPage.memory.editor == nil)
        #expect(model.toggleGoalsColumn())
        model.beginEditNote(note)
        model.updateNoteEditor(note.text + " always")
        #expect(model.toggleGoalsColumn())
        #expect(model.supervisorPage.memory.editor?.text == note.text + " always")
        // Kept while hidden, it holds no keyboard: a later change hands nothing over.
        #expect(!model.goalsColumnHasKeyboard)
        // Back with its column, its field has the keyboard again.
        #expect(model.toggleGoalsColumn() && model.goalsColumnHasKeyboard)
        // A note emptied: put away.
        model.updateNoteEditor("  ")
        #expect(model.toggleGoalsColumn() && model.supervisorPage.memory.editor == nil)
    }

    @Test func withBothOverlaysTheGoalsKeyClosesOnlyTheGoals() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 900)
        #expect(model.toggleFeedColumn() && model.toggleGoalsColumn())
        model.takeBoard(row: AssistantFixtures.plan.id)
        #expect(model.handle(KeyInput(key: "g", modifiers: [.control, .command])))
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPage.columns.feed == .overlay)
        #expect(!model.board.hasKeyboard && model.supervisorPanel.isFocused)
    }

    @Test func theBoardsKeysAreListedOnlyWithItsColumn() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 1_700)
        let boardKey = { model.activeShortcuts.contains { $0.scope == .board } }
        let memoryKey = { model.activeShortcuts.contains { $0.scope == .memory } }
        #expect(boardKey())
        #expect(model.toggleGoalsColumn())
        #expect(!boardKey())
        model.chooseSupervisorTab(.memory)
        #expect(!memoryKey())
        #expect(model.toggleGoalsColumn())
        #expect(memoryKey())
        // Over a narrow page's thread they are listed too.
        model.supervisorPageResized(to: 900)
        #expect(!memoryKey())
        #expect(model.toggleGoalsColumn() && memoryKey())
    }

    @Test func theKeysAreOffWhereTheyDoNothing() {
        let (model, _) = P.page()
        model.supervisorPageResized(to: 1_700)
        #expect(model.canToggleGoalsColumn && !model.canToggleFeedColumn)
        model.supervisorPageResized(to: 900)
        #expect(model.canToggleFeedColumn)
        model.show(.inbox)
        #expect(!model.canToggleGoalsColumn && !model.canToggleFeedColumn)
    }

    // MARK: Drawn

    @Test func noSuggestionTitleIsCutAtAnyWidth() throws {
        let model = LayoutFixtures.page(goals: 0)
        for width in Self.widths {
            if width < L.feedColumnMinPageWidth {
                model.supervisorPageResized(to: width)
                #expect(model.toggleFeedColumn())
            }
            let probe = TextFitProbe()
            let view = SupervisorPage(model: model).background(Palette.canvas).environment(\.textFitProbe, probe)
            _ = withoutAnimations { renderPNG(NSHostingController(rootView: view), size: CGSize(width: width, height: 900)) }
            let titles = model.suggestions.rows.map(\.title)
            #expect(Set(probe.fits.map(\.text)) == Set(titles), "every title was laid out at \(width)")
            for fit in probe.fits {
                let needed = Self.height(of: fit.text, width: fit.size.width)
                #expect(fit.size.height + 1 >= needed, "“\(fit.text)” is cut at \(width): \(fit.size.height) < \(needed)")
                // Nor clipped by its row: its frame lies inside the row's bounds.
                let row = try #require(probe.rows[fit.text])
                #expect(CGRect(origin: .zero, size: row).insetBy(dx: -1, dy: -1).contains(fit.frame), "“\(fit.text)” leaves its row")
            }
            // The long titles wrap: one of them takes more than one line.
            #expect(probe.fits.contains { $0.size.height > Self.height(of: "A", width: 400) + 1 })
        }
    }

    /// The height `text` needs in the title's font at `width`, measured by AppKit.
    static func height(of text: String, width: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let rect = NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
            with: CGSize(width: width + 1, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }

    @Test func thePageIsDrawnAtAStudiosAndALaptopsWidth() {
        for goals in [0, 3] {
            let model = LayoutFixtures.page(goals: goals)
            for width: CGFloat in [1_700, 1_100] {
                assertAppearances(
                    of: SupervisorPage(model: model).background(Palette.canvas), size: CGSize(width: width, height: 940),
                    named: "supervisor-layout-\(Int(width))-\(goals)-goals")
            }
        }
    }

    @Test func aNarrowPageIsDrawnWithItsColumnsOverTheThread() {
        let model = LayoutFixtures.page(goals: 3)
        model.supervisorPageResized(to: 900)
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        assertAppearances(
            of: SupervisorPage(model: model).background(Palette.canvas), size: CGSize(width: 900, height: 820),
            named: "supervisor-layout-900-overlays", appearances: [.aqua])
    }

    @Test func theColumnButtonsSayWhatTheyDo() {
        let (model, _) = P.page()
        #expect(SupervisorColumnToggles.goalsTitle(model) == "Goals")
        model.chooseSupervisorTab(.memory)
        #expect(SupervisorColumnToggles.goalsTitle(model) == "Memory")
        #expect(SupervisorColumnToggles.help("Memory", isShown: true, key: "⌃⌘G") == "Hide Memory (⌃⌘G)")
        #expect(SupervisorColumnToggles.help("Suggestions", isShown: false, key: nil) == "Show Suggestions")
        #expect(SupervisorColumnToggles.goalsTitle(Models.typical()) == "Goals")
        // The buttons do what the keys do.
        model.chooseSupervisorTab(.goals)
        model.supervisorPageResized(to: 900)
        let toggles = SupervisorColumnToggles(model: model, columns: model.supervisorPage.columns)
        toggles.toggleGoals()
        toggles.toggleFeed()
        #expect(model.supervisorPage.columns.goals == .overlay && model.supervisorPage.columns.feed == .overlay)
        // A width-only change moves nothing.
        let columns = SupervisorPageColumns(model: model, columns: model.supervisorPage.columns, width: 900)
        columns.goalsChanged(.init(open: false, width: 900), .init(open: false, width: 950))
        // Compact, a board of done goals only says there is none open.
        let done = AssistantFixtures.goal("Old goal", id: Fixtures.id(905), status: .done, project: nil)
        model.apply(.boardState([GoalWithSteps(goal: done, steps: [])]))
        #expect(BoardView.emptyText(model.board, editing: false, compact: true) == BoardView.noOpenGoalsText)
        #expect(BoardView.emptyText(model.board, editing: false, compact: false) == nil)
        #expect(BoardView.emptyText(model.board, editing: true, compact: true) == nil)
        #expect(SupervisorPageColumns.animation(reduceMotion: true) == nil)
        #expect(SupervisorPageColumns.animation(reduceMotion: false) == SupervisorPageColumns.columnEase)
        #expect(SupervisorPageColumns.overlays(L.columns(width: 900, state: .init(goalsOverlay: true))) == [true, false])
    }
}

/// The page with real-looking content: long suggestions, a long answer in the thread, and no
/// goals or three.
@MainActor
enum LayoutFixtures {
    typealias A = AssistantFixtures
    typealias S = SuggestionFixtures

    static let longIdea = S.item(
        .idea, S.idea.uuidString,
        title: "Split the session timeline store so the conversation stops measuring every row again when a tool call streams in",
        detail: "Each streamed tool call invalidates the whole timeline, so long conversations re-measure hundreds of rows "
            + "per second. Keeping one store per turn would limit the work to the turn that changed and keep scrolling smooth.",
        facts: S.idea.uuidString, action: .openIdea(S.idea), project: ProjectFixtures.path)
    static let longHook = S.item(
        .environment, "p:hook:long", title: "Two hooks in the website project name scripts that no longer exist on the Studio",
        detail: "post-tool: ./hooks/check-links.sh and pre-commit: ./scripts/lint-staged.sh were removed in the last merge; "
            + "every session in that project logs a hook error after each tool call.",
        urgency: .soon, action: .openDoctor(prompt: "Why do my hooks point at missing files?"), project: ProjectFixtures.path)
    static let briefing = S.item(
        .briefing, "daily", title: "Today's briefing: two sessions finished overnight and one waits on your review",
        detail: "2 finished · 1 waits on you · next: SessionBrain")

    static let answer = ThreadMessage(
        id: Fixtures.id(470), projectPath: ThreadMessage.globalThread, role: .supervisor,
        body: """
            **Three things need you today.** The website's hooks fail after every tool call, so its sessions log errors \
            and the Supervisor cannot tell a real failure from the noise. Fix those first: the Doctor can show which \
            scripts moved.

            - The SessionBrain step is ready to start; its brief is written and waits for your click.
            - The cold-start goal measured 1.4 s on the last run; lazy-loading the catalogs should take it under a second.
            - ripgrep has a patch release; nothing depends on the change, so it can wait for the weekly update.
            """,
        at: Fixtures.ago(120), ideaId: nil, contextLabel: nil)

    static var thirdGoal: GoalWithSteps {
        let goal = A.goal("Make the Supervisor page readable on a laptop", id: Fixtures.id(903), project: nil)
        return GoalWithSteps(goal: goal, steps: [
            A.step(8, goal: goal.id, title: "Give the chat the main column and cap its line length", workflow: .implement),
        ])
    }

    static func page(goals: Int) -> AppModel {
        let (model, _) = SupervisorPageFixtures.page()
        model.apply(.supervisorThread(SupervisorPanelFixtures.thread + [answer]))
        model.apply(.boardState(goals == 0 ? [] : [A.plan, SupervisorPageFixtures.coldStart, thirdGoal]))
        model.apply(.suggestions(items: [S.rg, briefing, longIdea, longHook], more: 0, mutes: []))
        model.cancelSupervisorComposer(isDocked: true)
        return model
    }
}
