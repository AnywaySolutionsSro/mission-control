import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// BUG1: "Open Idea" on an idea's row opens its project page with that idea shown and the
/// keyboard on it, whether the page was open, closed or still loading, and says so when the
/// idea is gone or the ideas never came.
@MainActor
struct OpenIdeaTests {
    typealias S = SuggestionFixtures
    typealias F = ProjectFixtures

    final class Clock: @unchecked Sendable {
        var now = Fixtures.now
    }

    /// An idea of the project page's fixtures, as the feed lists it.
    static let ideaId = Fixtures.id(103)
    static let row = S.item(
        .idea, ideaId.uuidString, title: "A weekly digest of decided requests", facts: ideaId.uuidString,
        action: .openIdea(ideaId), project: F.path)
    static let goneId = Fixtures.id(190)
    static let goneRow = S.item(
        .idea, goneId.uuidString, title: "Gone", facts: goneId.uuidString, action: .openIdea(goneId), project: F.path)

    /// The typical window on a clock the test moves.
    func makeModel(_ clock: Clock = Clock()) -> AppModel {
        _ = CardLayoutStore.measureForTests()
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.apply(.projects(Fixtures.projects))
        model.apply(.supervisorBudget(F.budget(.active)))
        model.apply(.suggestions(items: [Self.row, Self.goneRow, S.rg], more: 0, mutes: []))
        return model
    }

    /// The row's own button, as a click runs it.
    func click(_ item: Suggestion, in model: AppModel) {
        SuggestionRow(
            model: model, store: model.suggestions, row: SuggestionRowModel(item), isSelected: false,
            onTap: { model.suggestions.select($0) }
        ).act()
    }

    // MARK: The model

    @Test func aClosedPageOpensAndShowsTheIdeaWhenItsIdeasArrive() throws {
        let model = makeModel()
        click(Self.row, in: model)
        #expect(model.selection.projectPath == F.path)
        let page = try #require(model.projectPage)
        #expect(page.revealedIdeaId == nil && page.keyboardIdeaId == nil, "nothing to show before the ideas")
        model.apply(.projectState(F.state()))
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardIdeaId == Self.ideaId)
        #expect(page.revealToken == 1)
        #expect(model.toast == nil)
    }

    @Test func anOpenLoadedPageShowsTheIdeaAtOnce() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        #expect(model.projectPage === page, "the open page is kept")
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardIdeaId == Self.ideaId)
        #expect(page.revealToken == 1)
        // Again, after the card let the keyboard go: it is asked to take it once more.
        page.ideaKeyboardChanged(Self.ideaId, has: true)
        #expect(page.ideaWithKeyboard == Self.ideaId)
        page.ideaKeyboardChanged(Self.ideaId, has: false)
        #expect(page.keyboardIdeaId == nil && page.ideaWithKeyboard == nil)
        click(Self.row, in: model)
        #expect(page.keyboardIdeaId == Self.ideaId)
        #expect(page.revealToken == 2)
    }

    @Test func aPageStillLoadingShowsTheIdeaWhenAnUpdateBringsIt() throws {
        let model = makeModel()
        model.openProject(F.path)
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        #expect(page.revealedIdeaId == nil)
        // Another idea arriving first changes nothing; the one asked for shows.
        model.apply(.ideaUpdated(F.ideas[0]))
        #expect(page.revealedIdeaId == nil)
        model.apply(.ideaUpdated(F.ideas[2]))
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardIdeaId == Self.ideaId)
        // The state that follows does not show it a second time.
        model.apply(.projectState(F.state()))
        #expect(page.revealToken == 1)
    }

    @Test func anotherProjectsPageGivesWayToTheIdeasProject() throws {
        let model = makeModel()
        model.openProject(F.other)
        click(Self.row, in: model)
        #expect(model.selection.projectPath == F.path)
        model.apply(.projectState(F.state(project: F.other, notes: [])))
        #expect(model.projectPage?.revealedIdeaId == nil, "another project's state is not this page's")
        model.apply(.projectState(F.state()))
        #expect(model.projectPage?.revealedIdeaId == Self.ideaId)
    }

    @Test func aGoneIdeaSaysSo() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        click(Self.goneRow, in: model)
        #expect(model.projectPage?.revealedIdeaId == nil)
        #expect(model.toast?.message == ProjectPageStore.ideaGoneMessage)
        // Loaded later, the same.
        let other = makeModel()
        click(Self.goneRow, in: other)
        #expect(other.toast == nil)
        other.apply(.projectState(F.state()))
        #expect(other.toast?.message == ProjectPageStore.ideaGoneMessage)
        #expect(other.projectPage?.revealedIdeaId == nil)
        other.dismissToast()
        other.apply(.projectState(F.state()))
        #expect(other.toast == nil, "said once")
    }

    @Test func aDismissedIdeaIsGoneToo() {
        let model = makeModel()
        model.openProject(F.path)
        let dismissed = F.idea(3, title: "A weekly digest of decided requests", status: .dismissed, age: 1_800)
        model.apply(.projectState(F.state(ideas: [F.ideas[0], dismissed])))
        click(Self.row, in: model)
        #expect(model.toast?.message == ProjectPageStore.ideaGoneMessage)
    }

    @Test func ideasThatNeverArriveStopTheWaitWithANote() throws {
        let clock = Clock()
        let model = makeModel(clock)
        click(Self.row, in: model)
        let page = try #require(model.projectPage)
        clock.now = Fixtures.now.addingTimeInterval(ProjectPageStore.revealWait - 1)
        model.tick()
        #expect(model.toast == nil, "still waiting")
        clock.now = Fixtures.now.addingTimeInterval(ProjectPageStore.revealWait)
        model.tick()
        #expect(model.toast?.message == ProjectPageStore.ideasDidNotLoadMessage)
        model.dismissToast()
        model.apply(.projectState(F.state()))
        #expect(page.revealedIdeaId == nil, "a wait that ended shows nothing later")
        #expect(model.toast == nil)
        model.tick()
        #expect(model.toast == nil)
    }

    @Test func aRowWithNoProjectOpensNothing() {
        let model = makeModel()
        let orphan = S.item(.idea, Self.goneId.uuidString, title: "x", action: .openIdea(Self.goneId))
        model.suggestions.open(SuggestionRowModel(orphan))
        #expect(model.projectPage == nil)
        // An empty path opens nothing, and the page that is open shows nothing of it.
        model.openProject(F.other)
        model.apply(.projectState(F.state(project: F.other)))
        let empty = S.item(.idea, Self.ideaId.uuidString, title: "x", action: .openIdea(Self.ideaId), project: "")
        model.suggestions.open(SuggestionRowModel(empty))
        #expect(model.selection.projectPath == F.other)
        #expect(model.projectPage?.revealedIdeaId == nil)
        #expect(model.toast == nil)
    }

    @Test func theCardShowsWhatTheFeedOpened() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        let idea = try #require(page.idea(Self.ideaId))
        let card = IdeaCard(model: model, idea: idea, isDiscussing: false)
        #expect(card.isRevealed)
        #expect(card.rationaleLines == nil, "shown whole")
        let other = IdeaCard(model: model, idea: page.ideas[0], isDiscussing: false)
        #expect(!other.isRevealed)
        #expect(other.rationaleLines == IdeaCard.collapsedRationaleLines)
        card.keyboardChanged(true)
        #expect(page.ideaWithKeyboard == Self.ideaId)
        other.keyboardChanged(false)
        #expect(page.ideaWithKeyboard == Self.ideaId, "another card letting go changes nothing")
    }

    // MARK: The real window

    /// The window as the app draws it, with `model` in it.
    func window(_ model: AppModel) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// The idea's card holds the keyboard: the page says so, and the window's first
    /// responder is no longer the root's.
    func cardHasKeyboard(_ model: AppModel, in window: NSWindow, root: NSResponder?) async -> Bool {
        await SuggestionsFocusTests.settled {
            model.projectPage?.ideaWithKeyboard == Self.ideaId && window.firstResponder !== root
        }
    }

    /// The root's keyboard, once it has taken it from the window.
    func rootResponder(_ window: NSWindow) async -> NSResponder? {
        #expect(await SuggestionsFocusTests.settled { window.firstResponder.map { $0 !== window } ?? false })
        return window.firstResponder
    }

    @Test(.timeLimit(.minutes(15))) func fromHomeTheClosedPageOpensWithTheKeyboardOnTheIdea() async throws {
        let model = makeModel()
        // A host that serves the assistant: the page draws its goals board above the ideas too.
        model.apply(hostFeatures: [.supervisorAssistant])
        model.show(.home)
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        click(Self.row, in: model)
        model.apply(.projectState(F.state()))
        #expect(await cardHasKeyboard(model, in: window, root: root))
        #expect(model.isShowingProject)
        #expect(model.projectPage?.revealedIdeaId == Self.ideaId)
    }

    @Test(.timeLimit(.minutes(15))) func anOpenPageMovesTheKeyboardToTheIdea() async throws {
        let model = makeModel()
        model.show(.home)
        // The window opens on Home, so AppKit's first key view is not the page's note field:
        // the root holds the keyboard, as it does when the page is opened later.
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        #expect(await SuggestionsFocusTests.settled { model.projectPage?.hasLoaded == true && window.firstResponder === root })
        #expect(model.projectPage?.ideaWithKeyboard == nil)
        click(Self.row, in: model)
        #expect(await cardHasKeyboard(model, in: window, root: root))
    }

    @Test(.timeLimit(.minutes(15))) func aLoadingPageGivesTheIdeaTheKeyboardWhenItArrives() async throws {
        let model = makeModel()
        model.openProject(F.path)
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        click(Self.row, in: model)
        // The page is drawn while it loads, then the ideas come.
        #expect(await SuggestionsFocusTests.settled { model.projectPage?.hasLoaded == false && window.firstResponder != nil })
        model.apply(.projectState(F.state()))
        #expect(await cardHasKeyboard(model, in: window, root: root))
    }
}
